package ui

import (
	"math"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/internal/scene"
	"github.com/egoist/mygo/internal/text"
)

// area lays out and shows the text of a TextArea a paragraph at a time, as
// a List does its rows: each paragraph keeps its layout until an edit
// changes it, those in view are laid out, and the heights of the others
// are guessed from how wide they are (heights) until they are measured,
// the rest of the text a few at a time while it shows (measureRest), so
// that the scroll bar holds still. Text laid out whole, as
// text elements and single-line inputs are, makes the same lines, since
// the text system breaks lines a paragraph at a time too.
//
// The area scrolls as a scroll container does (flagScrollY): the wheel and
// the scroll bar move the state's offset, which the area keeps by a
// paragraph and how far into it the view starts (anchor, anchorOff), so
// that the view stays put as the heights above it are measured.
type area struct {
	hs heights
	// params are those of the layouts, without their text; version is
	// the buffer's the heights are of, and line a line of an empty text.
	params  text.Params
	version uint64
	line    text.Line
	// col is how wide a column of a narrow letter is in the params' font,
	// as a line of words averages it, by which paragraphs are guessed.
	col float32
	// next is the paragraph measureRest measures from.
	next int

	scroll     float64 // the content's y at the top of the view
	anchor     int
	anchorOff  float64
	lastScroll float64 // the state's offset after the last layout
	// reveal scrolls the caret into view at the next layout, after an
	// edit, a move of the caret or a press.
	reveal bool
	// first and last are the paragraphs the view shows; laid counts those
	// with a layout.
	first, last int
	laid        int
	// wrapped is the height of the whole text wrapped at a width, for a text
	// area that grows with it (Lines), and the params it is of.
	wrapped        float32
	wrappedParams  text.Params
	wrappedVersion uint64
	wrappedCompose string
}

// wrappedHeight returns the height of the text, with an input method's
// composition, wrapped at the content width cw.
func (a *area) wrappedHeight(e *node, ed *editor, cw float32) float32 {
	params := e.textParams(max(cw, 1))
	if ed.buf.indexed {
		params.KeepSpaces, params.MaxLines = true, 0
		if params != a.wrappedParams || a.wrappedVersion != ed.buf.version || a.wrappedCompose != ed.compose {
			empty := params
			empty.Text = ""
			limit := float32(ed.lines[1]) * textSystem().Layout(empty).Lines[0].Height
			var height float32
			for p := 0; p < len(ed.buf.paras) && height < limit; p++ {
				part := params
				part.Text = ed.buf.text(p)
				if ed.compose != "" && p == ed.buf.para(ed.caret) {
					at := runeOffset(part.Text, ed.caret-ed.buf.start(p))
					part.Text = part.Text[:at] + ed.compose + part.Text[at:]
				}
				part.Spans = ed.rangeKey(ed.buf.start(p), ed.buf.end(p))
				height += textSystem().Shape(part).Height
			}
			a.wrapped, a.wrappedParams, a.wrappedVersion = height, params, ed.buf.version
			a.wrappedCompose = ed.compose
		}
		return a.wrapped
	}
	params.Text = ed.displayText()
	params.KeepSpaces, params.MaxLines = true, 0
	// Bold runs take more room, so the text may wrap sooner.
	params.Spans = ed.rangeKey(0, ed.buf.n)
	if params != a.wrappedParams {
		a.wrappedParams = params
		a.wrapped = textSystem().Layout(params).Height
	}
	return a.wrapped
}

// maxLaid is how many paragraphs keep their layouts out of view, beyond
// those in view: those further from it give theirs up, keeping their
// heights.
const maxLaid = 512

// edited follows an edit of the buffer: the paragraphs from first, which
// were old, are now after others, without a layout.
func (a *area) edited(b *buffer, first int, old []paragraph, after int) {
	for _, o := range old {
		if o.layout != nil {
			a.laid--
		}
	}
	if a.version+1 == b.version {
		a.version = b.version
		if len(old) == after {
			for k, o := range old {
				switch {
				case o.known:
					a.hs.add(first+k, -float64(o.h), 1)
				case o.guessed:
					a.hs.add(first+k, -float64(o.guess), 1)
				}
				if a.col > 0 {
					pr := &b.paras[first+k]
					pr.guess, pr.guessed = a.guessHeight(b.columns(first+k)), true
					a.hs.add(first+k, float64(pr.guess), -1)
				}
			}
		} else {
			a.guessAll(b)
			a.hs.reset(b.paras)
		}
		a.next = min(a.next, first)
	}
	switch {
	case a.anchor >= first+len(old):
		a.anchor += after - len(old)
	case a.anchor > first:
		a.anchor, a.anchorOff = first, 0
	}
	a.reveal = true
}

// sync gets the heights in step with the buffer and the layouts' params,
// which a new width or style changes.
func (a *area) sync(b *buffer, params text.Params) {
	// Unwrapped paragraphs keep their heights when the box changes
	// width. A paragraph that needs to realign does so when it is used.
	if params.NoWrap {
		previous := a.params
		previous.Width = params.Width
		if params == previous {
			a.params.Width = params.Width
		}
	}
	if params != a.params {
		for i := range b.paras {
			pr := &b.paras[i]
			pr.layout, pr.h, pr.known, pr.guessed = nil, 0, false, false
		}
		a.laid = 0
		a.params = params
		a.version = 0
		empty := params
		empty.Text = ""
		a.line = textSystem().Layout(empty).Lines[0]
		words := params
		words.Text, words.Width, words.NoWrap = sampleWords, 0, true
		a.col = textSystem().Layout(words).Width / float32(len(sampleWords))
	}
	if a.version != b.version || len(a.hs.measured) != len(b.paras)+1 {
		if a.version != b.version {
			a.laid = 0 // a new text: its paragraphs have no layouts
		}
		a.guessAll(b)
		a.hs.reset(b.paras)
		a.next = 0
		a.version = b.version
		a.anchor = min(a.anchor, len(b.paras)-1)
	}
	m, unknown := a.hs.totals()
	if n := len(b.paras) - unknown; n > 0 {
		a.hs.est = m / float64(n)
	} else {
		a.hs.est = float64(a.line.Height)
	}
}

// paraLayout returns the layout of paragraph p, with the composition of an
// input method in the paragraph of the caret.
func (a *area) paraLayout(ed *editor, p int) *text.Layout {
	b := &ed.buf
	pr := &b.paras[p]
	compose := ""
	if ed.compose != "" && p == b.para(ed.caret) {
		compose = ed.compose
	}
	block, inBlock := ed.blockHeight(p)
	var gap float32
	var spans string
	if inBlock {
		// Its text takes no room, the box of the block all there is.
		n := b.end(p) - b.start(p) + utf8.RuneCountInString(compose)
		spans = text.EncodeSpans([]text.Span{{End: n, ObjectWidth: hiddenWidth}})
	} else {
		spans, block, gap = ed.rangeKeyKeeping(b.start(p), b.end(p), pr.spans), -1, ed.gapAbove(p)
	}
	if pr.layout != nil && pr.compose == compose && pr.spans == spans && pr.block == block && pr.gap == gap &&
		a.sameParagraphWidth(pr.layout) {
		return pr.layout
	}
	t := b.text(p)
	if compose != "" {
		at := runeOffset(t, ed.caret-b.start(p))
		t = t[:at] + compose + t[at:]
	}
	params := a.params
	// A paragraph's layout outlives edits elsewhere. Its text must not
	// pin the old document when the buffer replaces it with a new string.
	if !b.indexed && len(t) < b.byteLen() {
		t = strings.Clone(t)
	}
	params.Text, params.Spans = t, spans
	l := textSystem().Shape(params)
	if inBlock {
		l = collapsed(l, block)
	} else if gap > 0 {
		l = lowered(l, gap)
	}
	if pr.layout == nil {
		a.laid++
	}
	switch {
	case pr.known:
		a.hs.add(p, float64(l.Height-pr.h), 0)
	case pr.guessed:
		a.hs.add(p, float64(l.Height-pr.guess), 0)
	default:
		a.hs.add(p, float64(l.Height), -1)
	}
	pr.layout, pr.compose, pr.spans, pr.block, pr.gap, pr.h, pr.known = l, compose, spans, block, gap, l.Height, true
	pr.guessed = false
	return l
}

func (a *area) sameParagraphWidth(l *text.Layout) bool {
	return l.Params.Width == a.params.Width || a.params.NoWrap &&
		(a.params.Align == text.Left || a.params.Align == text.Start && len(l.Lines) == 1 && !l.Lines[0].RTL)
}

// sampleWords is a line of words whose letters average how wide a column
// of a narrow letter is in a font.
const sampleWords = "The quick brown fox jumps over the lazy dog, 0123456789."

// guessHeight returns how high a paragraph of cols columns is guessed to
// be: as many lines as it fills of the width, or one where lines do not
// wrap.
func (a *area) guessHeight(cols int) float32 {
	rows := 1
	if w := a.params.Width; w > 0 && !a.params.NoWrap && cols > 0 {
		rows = max(1, int(math.Ceil(float64(float32(cols)*a.col/w))))
	}
	return float32(rows) * a.line.Height
}

// guessAll guesses the heights of the paragraphs not measured nor guessed
// yet; those of an indexed text too long to count stay estimated as the
// paragraphs measured average.
func (a *area) guessAll(b *buffer) {
	if a.col <= 0 {
		return
	}
	if b.indexed {
		b.countColumns()
	}
	for i := range b.paras {
		pr := &b.paras[i]
		if pr.known || pr.guessed || b.indexed && !pr.counted {
			continue
		}
		pr.guess, pr.guessed = a.guessHeight(b.columns(i)), true
	}
}

// measureBudget is how long a frame measures the paragraphs out of view
// at most (measureRest): a short text all at once.
const measureBudget = 4 * time.Millisecond

// maxMeasured is how many paragraphs a text has at most for measureRest to
// measure them all, frame after frame: those of a longer one stay guessed
// until they show.
const maxMeasured = 50_000

// measureRest lays out the paragraphs not measured yet, from the top, for
// measureBudget, and asks for the next frame to go on until all are: the
// height of the text, and the scroll bar, come to be what they are rather
// than guessed, which wrapping lines make far off. Those far from the
// view give up their layouts at once, keeping their heights. Where lines
// do not wrap, the guesses hold.
func (a *area) measureRest(e *node, ed *editor) {
	b := &ed.buf
	n := len(b.paras)
	if a.next >= n || a.params.NoWrap || a.params.Width <= 0 || n > maxMeasured {
		return
	}
	start := time.Now()
	lo, hi := a.first-maxLaid/4, a.last+maxLaid/4
	for k := 0; a.next < n; a.next++ {
		pr := &b.paras[a.next]
		if pr.known {
			continue
		}
		if k++; k%16 == 0 && time.Since(start) > measureBudget {
			e.c.rt.animating = true
			return
		}
		had := pr.layout != nil
		a.paraLayout(ed, a.next)
		if !had && (a.next < lo || a.next > hi) {
			pr.layout = nil
			a.laid--
		}
	}
}

// collapsed returns a copy of l whose lines take no room but the first,
// h high, as a paragraph of a TextBlock shows.
func collapsed(l *text.Layout, h float32) *text.Layout {
	c := *l
	c.Lines = slices.Clone(l.Lines)
	for i := range c.Lines {
		line := &c.Lines[i]
		line.Y, line.Height, line.Baseline, line.Ascent, line.Descent = 0, 0, 0, 0, 0
	}
	c.Lines[0].Height, c.Lines[0].Ascent = h, h
	c.Height = h
	return &c
}

// lowered returns a copy of l with gap of room above its first line, its
// lines and glyphs moved down by it, as a paragraph with a TextGap shows.
func lowered(l *text.Layout, gap float32) *text.Layout {
	c := *l
	c.Lines = slices.Clone(l.Lines)
	for i := range c.Lines {
		line := &c.Lines[i]
		line.Y += gap
		line.Baseline += gap
		line.Glyphs = slices.Clone(line.Glyphs)
		for k := range line.Glyphs {
			line.Glyphs[k].Y += gap
		}
	}
	c.Height += gap
	return &c
}

// local returns where rune i of paragraph p is in its layout, which holds
// the composition after the caret.
func (a *area) local(ed *editor, p, i int) int {
	l := i - ed.buf.start(p)
	if ed.compose != "" && i > ed.caret && p == ed.buf.para(ed.caret) {
		l += utf8.RuneCountInString(ed.compose)
	}
	return l
}

// global returns the rune of the text at index l of the layout of
// paragraph p.
func (a *area) global(ed *editor, p, l int) int {
	start := ed.buf.start(p)
	if ed.compose != "" && p == ed.buf.para(ed.caret) {
		n, c := utf8.RuneCountInString(ed.compose), ed.caret-start
		switch {
		case l > c+n:
			l -= n
		case l > c:
			l = c
		}
	}
	return min(start+l, ed.buf.end(p))
}

// caretAt returns the caret before rune i, extra runes into a
// composition there: its x, top and height in the content.
func (a *area) caretAt(ed *editor, i, extra int) (x float32, y float64, h float32) {
	p := ed.buf.para(i)
	l := a.paraLayout(ed, p)
	affinity := text.Downstream
	if i == ed.caret {
		affinity = ed.caretAffinity
	}
	x, ly, h := l.CaretAt(text.CaretPosition{Index: a.local(ed, p, i) + extra, Affinity: affinity})
	return x, a.hs.top(p) + float64(ly), h
}

// lineEdges returns the edges of the visual line holding rune i.
func (a *area) lineEdges(ed *editor, i int) (int, int) {
	p := ed.buf.para(i)
	l := a.paraLayout(ed, p)
	line := &l.Lines[l.LineAt(a.local(ed, p, i))]
	return a.global(ed, p, line.Start), a.global(ed, p, line.End)
}

// firstLine returns the first line of the text, or a line of an empty text
// while the first paragraph has no layout.
func (a *area) firstLine(b *buffer) *text.Line {
	if l := b.paras[0].layout; l != nil {
		return &l.Lines[0]
	}
	return &a.line
}

// indexAt returns the rune of the caret position closest to (x, y) in the
// content.
func (a *area) indexAt(ed *editor, x float32, y float64) int {
	return a.positionAt(ed, x, y).Index
}

func (a *area) positionAt(ed *editor, x float32, y float64) text.CaretPosition {
	return a.hitPosition(ed, x, y, false)
}

func (a *area) documentPositionAt(ed *editor, x float32, y float64) text.CaretPosition {
	return a.hitPosition(ed, x, y, true)
}

func (a *area) hitPosition(ed *editor, x float32, y float64, virtual bool) text.CaretPosition {
	n := len(ed.buf.paras)
	y = max(y, 0)
	p := a.hs.at(y)
	// Laying the paragraph out may show it is not as high as estimated.
	for range n {
		l := a.paraLayout(ed, p)
		top := a.hs.top(p)
		switch {
		case y < top && p > 0:
			p--
		case y >= top+float64(l.Height) && p < n-1:
			p++
		default:
			position := l.PositionAt(x, float32(y-top))
			if virtual {
				position.Index += ed.buf.start(p)
				if ed.compose != "" && p > ed.buf.para(ed.caret) {
					position.Index += utf8.RuneCountInString(ed.compose)
				}
			} else {
				position.Index = a.global(ed, p, position.Index)
			}
			return position
		}
	}
	return text.CaretPosition{Index: ed.buf.n, Affinity: text.Upstream}
}

// setScroll scrolls the content to y, keeping the place by the paragraph
// there.
func (a *area) setScroll(y float64) {
	a.scroll = y
	a.anchor = a.hs.at(y)
	a.anchorOff = y - a.hs.top(a.anchor)
}

// layout lays the text area out in a content box of cw×ch: the
// paragraphs in view, the caret's when it is to be revealed, and where the
// view is.
func (a *area) layout(e *node, cw, ch float32) {
	ed := e.st.editor
	b := &ed.buf
	params := e.textParams(cw)
	params.KeepSpaces, params.MaxLines = true, 0
	a.sync(b, params)

	st := e.st
	if st.scrollY != a.lastScroll {
		a.setScroll(st.scrollY) // the wheel or the scroll bar
	}
	// The view keeps its place by its anchor (place) as the paragraphs
	// above it are measured.
	a.measureRest(e, ed)
	// The text shows through the padding, inside the border.
	above, below := e.pad[0], e.pad[2]
	a.place(ed, ch, above, below)
	if ed.dragging && st.pressed {
		// The selection follows the pointer held, over the text as this
		// frame lays it out.
		from, to := ed.anchor, ed.caret
		rt := e.c.rt
		x, y := st.local(rt.pointerX, rt.pointerY)
		ed.drag(x, y)
		if ed.anchor != from || ed.caret != to {
			// The view built this frame read the selection before.
			rt.requestFrame()
		}
	}
	if a.reveal {
		a.reveal = false
		_, y, h := a.caretAt(ed, ed.caret, ed.composeCaret)
		switch {
		case y < a.scroll:
			a.setScroll(y)
		case y+float64(h) > a.scroll+float64(ch):
			// Measure the paragraphs above the caret's that the view will
			// show, so that the caret ends at its bottom whatever their
			// heights were estimated.
			p := b.para(ed.caret)
			for q, room := p-1, y+float64(h)-a.hs.top(p); q >= 0 && room < float64(ch); q-- {
				room += float64(a.paraLayout(ed, q).Height)
			}
			_, y, h = a.caretAt(ed, ed.caret, ed.composeCaret)
			a.setScroll(y + float64(h) - float64(ch))
		}
		a.place(ed, ch, above, below)
	}
	total := a.hs.top(len(b.paras))
	if s := max(0, min(a.scroll, total-float64(ch))); s != a.scroll {
		a.setScroll(s)
		a.place(ed, ch, above, below)
		total = a.hs.top(len(b.paras))
	}
	st.scrollTo(st.scrollX, a.scroll)
	a.lastScroll = a.scroll
	e.contentW, e.contentH = float64(e.w), total+float64(e.padY())
	if a.laid > maxLaid+a.last-a.first {
		a.forget(b)
	}
}

// place lays out the paragraphs in view, from the anchor down, with those
// showing in the bands above and below the view, and keeps the view where
// the anchor is.
func (a *area) place(ed *editor, ch, above, below float32) {
	n := len(ed.buf.paras)
	a.anchor = max(0, min(a.anchor, n-1))
	a.paraLayout(ed, a.anchor)
	a.first = a.anchor
	for a.first > 0 && a.hs.top(a.anchor)+a.anchorOff-a.hs.top(a.first) < float64(above) {
		a.first--
		a.paraLayout(ed, a.first)
	}
	// The heights from the first paragraph shown are known now: the place
	// is by the paragraph the offset falls in.
	a.setScroll(max(0, a.hs.top(a.anchor)+a.anchorOff))
	y := a.hs.top(a.first)
	p := a.first
	for ; p < n; p++ {
		y += float64(a.paraLayout(ed, p).Height)
		if y >= a.scroll+float64(ch+below) {
			break
		}
	}
	a.last = min(p, n-1)
}

// forget drops the layouts of the paragraphs far from view, keeping their
// heights.
func (a *area) forget(b *buffer) {
	lo, hi := a.first-maxLaid/4, a.last+maxLaid/4
	for i := range b.paras {
		if (i < lo || i > hi) && b.paras[i].layout != nil {
			b.paras[i].layout = nil
			a.laid--
		}
	}
}

// paint paints the paragraphs in view, the selection, the composition and
// the caret, with the content's top at oy.
func (a *area) paint(e *node, p *Painter, ox, oy float32) {
	ed := e.st.editor
	b := &ed.buf
	t := e.c.theme
	ts := e.resolvedText()
	focused := e.Focused()
	last := len(b.paras) - 1
	for i := a.first; i <= a.last; i++ {
		l := a.paraLayout(ed, i)
		y := oy + float32(a.hs.top(i)-a.scroll)
		start, end := b.start(i), b.end(i)
		sp := ed.rangePaint(start, end)
		p.textBackgrounds(l, ox, y, ts, sp)
		if focused {
			for _, selected := range ed.selectedRanges() {
				sa, sz := selected.Start, selected.End
				if sa == sz || sa > end || sz < start || sz == start && i > 0 && sa < start {
					continue
				}
				from, to := a.local(ed, i, max(sa, start)), a.local(ed, i, min(sz, end))
				for _, r := range l.SelectionVisual(from, to, sz > end && i < last) {
					p.Fill(Rect{ox + r.X, y + r.Y, r.W, r.H}, ts.selectionColor(t), 0)
				}
			}
		}
		p.textForeground(l, ox, y, ts.color, ts, sp)
		if e.objectFn != nil && paintObjects != nil {
			paintObjects(p, l, ox, y, func(p *Painter, at int, r Rect) {
				if r.W > hiddenWidth {
					e.objectFn(p, a.global(ed, i, at), r)
				}
			})
		}
		if ed.blockFn != nil {
			if k, ok := ed.blockAt(i); ok && ed.blocks[k].First == i {
				ed.blockFn(p, ed.blocks[k], Rect{ox, y, ed.contentW, l.Height})
			}
		}
		if ed.compose != "" && b.para(ed.caret) == i {
			c := ed.caret - start
			for _, r := range l.Selection(c, c+utf8.RuneCountInString(ed.compose)) {
				p.Fill(Rect{ox + r.X, y + r.Y + r.H - 2, r.W, 1}, ts.color, 0)
			}
		}
	}
	if focused && !ed.readOnly && p.caretVisible() {
		x, y, h := a.caretAt(ed, ed.caret, ed.composeCaret)
		p.add(scene.Op{Kind: scene.OpFill, Rect: p.snap(Rect{ox + x, oy + float32(y-a.scroll), 0, h}), Color: t.Accent.scene(), Wide: p.wide(t.Accent, Color{}, Color{}), Opacity: p.opacity})
		op := &p.s.Ops[len(p.s.Ops)-1]
		op.Rect.W = max(round(p.scale), 1)
	}
}
