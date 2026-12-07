package main

import (
	"context"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/lsp"
	"lidelle/locales"
)

// How a hover card sits by what it is of: no wider or higher than these,
// gap from its line and margin from its editor's edges.
const (
	hoverMaxW   = 520
	hoverMaxH   = 320
	hoverGap    = 4
	hoverMargin = 8
	// hoverAbove is the room above its line a card goes above in, even
	// with more below: it reads above the line, which it leaves in sight.
	hoverAbove = 160
)

// hoverCard is what Show Hover shows: Markdown of the language server and
// the plugins, by what it is of in an editor, while its caret and text stay.
type hoverCard struct {
	tree *viewNode
	// sig is the code it starts with, as a signature, and docs the rest.
	sig, docs []markdownBlock
	ed        *editor
	// at is the rune it is of: where the server's range starts on the
	// caret's line, else the caret.
	at int
	// Diagnostics follow the queried position even if documentation anchors elsewhere.
	diagAt  int
	buffer  *ui.TextBuffer
	version uint64
	sel     [2]int
	// x is where at stands across its line, measured once, for an editor
	// that does not wrap.
	x      float32
	xKnown bool
	rect   ui.Rect // where the card laid out last, empty before
	over   bool
	// focused has the arrows and the page keys scroll the card, as Show
	// Hover asked again while it shows does, until another key.
	focused bool
	scroll  *ui.ScrollState
	// auto is a card the pointer asked for, resting on a name: it goes
	// as the pointer leaves the name and the card.
	auto bool
	// waiting is a card of diagnostics alone while documentation is asked
	// for: it shows readingShows after waitFrom unless the answer comes
	// first, so documentation that answers sooner moves nothing in it.
	waiting  bool
	waitFrom time.Time
}

// newHoverCard is the card of Markdown text for rune at of d, the caret
// or the pointer's, of the server's range span or none.
func newHoverCard(d *editor, text string, span *lsp.Range, at int) *hoverCard {
	buf := d.hoverBuffer()
	snap := buf.Snapshot()
	h := &hoverCard{scroll: ui.NewScrollState(), tree: &viewNode{Type: "markdown", Text: text}, ed: d, at: at, diagAt: at, buffer: buf, version: snap.Version(), sel: d.sel}
	if span != nil {
		start := posRune(snap, fromLSP(span.Start))
		if at := min(at, snap.Len()); start <= at && snap.LineAt(start) == snap.LineAt(at) {
			h.at = start
		}
	}
	blocks := parseMarkdown([]byte(text), "", "", nil)
	n := 0
	for n < len(blocks) && blocks[n].kind == markdownCodeBlock {
		n++
	}
	h.sig, h.docs = blocks[:n], blocks[n:]
	if n > 0 && len(h.docs) > 0 && h.docs[0].kind == markdownRule {
		h.docs = h.docs[1:] // the signature's own line parts them
	}
	return h
}

// staleHover reports whether the card no longer goes: its caret or text
// changed, or its editor is not the active one; the pointer's, that the
// pointer rests in another.
func (a *app) staleHover(h *hoverCard) bool {
	if buf := h.ed.hoverBuffer(); buf != h.buffer || buf.Version() != h.version || h.ed.sel != h.sel {
		return true
	}
	if h.auto {
		return a.rest.ed != h.ed
	}
	return a.activeEditor() != h.ed
}

// pointerHover is the name the pointer rests on in an editor, whose card
// is asked for once it rested there hoverDwell, by the frames' clock.
type pointerHover struct {
	ed *editor
	// word is the runes of the name, at the rune the pointer came to it
	// at, and version and scroll the text and the editor's offsets it
	// was found in.
	word    [2]int
	at      int
	version uint64
	scroll  [2]float32
	since   time.Time
	asked   bool
	// ctx is the question asked, and cancel stops it.
	ctx    context.Context
	cancel context.CancelFunc
	restKept
}

// restKept is what dropping the name the pointer rested on keeps.
type restKept struct {
	// hushed is that a key, a press, Escape, a scroll or an edit went on
	// from the name the pointer is on: no name is asked of until the
	// pointer moves.
	hushed bool
	// probe is the pointer the name was last found for, kept as the
	// pointer stays still, and found what was found there.
	probe restProbe
	found restFound
}

// restProbe is what the name under the pointer depends on.
type restProbe struct {
	ed                 *editor
	x, y, sx, sy, w, h float32
	version            uint64
}

type restFound struct {
	word [2]int
	at   int
	ok   bool
}

// dropRest forgets the name the pointer rested on: its question, asked
// or to come, and its card.
func (a *app) dropRest() {
	r := &a.rest
	if r.cancel != nil {
		r.cancel()
	}
	if h := a.hover; h != nil && h.auto {
		a.hover = nil
	}
	*r = pointerHover{restKept: r.restKept}
}

// hushRest drops the name the pointer rested on, and asks of none until
// the pointer moves.
func (a *app) hushRest() {
	a.dropRest()
	a.rest.hushed = true
}

// restHover follows the pointer over the text of d as its frame is built:
// the name it rests on hoverDwell asks for its card, quietly, which stays
// while the pointer is over the name or the card, and goes as it leaves
// them. A press, a drag, a key held, the editor scrolling or its text
// changing goes on from the name, until the pointer moves again.
func (a *app) restHover(d *editor, g geometry, snap ui.TextSnapshot, live bool) {
	c := ui.Current()
	r := &a.rest
	px, py := d.pointer.X, d.pointer.Y
	view := d.lastView
	if d.pressing || d.selecting || c.Modifiers() != 0 {
		a.hushRest()
		return
	}
	if h := a.hover; h != nil && h.auto && h.ed == d && r.ed == d {
		if h.over {
			return
		}
		// Into the card, to read or scroll it, over the gap to it.
		if at, ok := a.hoverAnchor(h); ok && h.holds(view.X+px-d.hscroll.X(), view.Y+py, at) {
			return
		}
	}
	if !d.pointerOver || !a.prefs().EditorHover || live || a.hover != nil && !a.hover.auto {
		if r.ed == d {
			a.dropRest()
		}
		return
	}
	scroll := [2]float32{d.hscroll.X(), d.vscroll.Y()}
	if r.ed == d && (r.version != snap.Version() || r.scroll != scroll) {
		a.hushRest()
		return
	}
	var found restFound
	if !r.hushed && px-d.hscroll.X() >= d.textX && py >= float32(len(d.sticky))*a.font.lineH {
		probe := restProbe{d, px, py, d.hscroll.X(), d.vscroll.Y(), view.W, g.height(), snap.Version()}
		if r.probe != probe {
			r.probe = probe
			word, at, ok := a.pointedWord(d, g, snap, px-d.textX, py+d.vscroll.Y()-editorPadY)
			if !ok {
				at, ok = a.pointedRune(d, g, snap, px-d.textX, py+d.vscroll.Y()-editorPadY)
				if d.paged == nil {
					ok = ok && len(diagnosticsAt(d, at)) > 0
				}
				word = [2]int{at, at + 1}
			}
			if d.paged != nil && ok {
				ok = len(diagnosticsAt(d, at)) > 0
			}
			r.found = restFound{word: word, at: at, ok: ok}
		}
		found = r.found
	}
	if !found.ok {
		if r.ed == d {
			a.dropRest()
		}
		return
	}
	if r.ed == d && r.word == found.word {
		if h := a.hover; h != nil && h.auto && h.ed == d {
			h.diagAt = found.at
		}
		if !r.asked {
			if wait := hoverDwell - c.Now().Sub(r.since); wait > 0 {
				c.After(wait, a.invalidate)
			} else {
				r.asked = true
				a.askHover(d, r.at, r)
			}
		}
		return
	}
	a.dropRest()
	r.ed, r.word, r.at, r.version, r.scroll, r.since = d, found.word, found.at, snap.Version(), scroll, c.Now()
	c.After(hoverDwell, a.invalidate)
}

// defPointed reports whether the pointer is on a name in the text of d
// that a click goes to the definition of, as Cmd is held: the hand it
// shows then says so. It asks the server nothing, only whether one that
// goes to definitions runs, and finds the name again only as the pointer,
// the offsets or the text move.
func (a *app) defPointed(d *editor, g geometry, snap ui.TextSnapshot) bool {
	c := ui.Current()
	if !defGesture(d, c.Modifiers()) || !d.pointerOver || d.pressing || d.selecting {
		return false
	}
	px, py, over := d.pointer.X, d.pointer.Y, d.pointerOver
	if !over || px-d.hscroll.X() < d.textX || py < float32(len(d.sticky))*a.font.lineH {
		return false
	}
	if cl := a.lspRunningFor(d.document).live(); cl == nil || !cl.Definition() {
		return false
	}
	probe := restProbe{d, px, py, d.hscroll.X(), d.vscroll.Y(), d.lastView.W, g.height(), snap.Version()}
	if d.defProbe != probe {
		d.defProbe = probe
		_, _, d.defFound = a.pointedWord(d, g, snap, px-d.textX, py+d.vscroll.Y()-editorPadY)
	}
	return d.defFound
}

// holds reports whether the window's point (x, y) is on the card or in
// the gap between it and its anchor at, which the pointer crosses to it.
func (h *hoverCard) holds(x, y float32, at ui.Rect) bool {
	r := h.rect
	if r.W <= 0 || x < r.X || x > r.X+r.W {
		return false
	}
	return y >= min(r.Y, at.Y+at.H) && y <= max(r.Y+r.H, at.Y)
}

// pointedWord returns the name of word runes at (x, y) in an editor's
// text, x from the text's left and y from its first line's top as g
// places the lines, and the rune there: none over the space past a line's
// end, at a fold's mark, or on a rune not of a name.
func (a *app) pointedWord(d *editor, g geometry, snap ui.TextSnapshot, x, y float32) (word [2]int, at int, ok bool) {
	at, ok = a.pointedRune(d, g, snap, x, y)
	if !ok {
		return
	}
	s, e := snap.LineRange(snap.LineAt(at))
	runes := []rune(snap.Slice(s, e))
	i := at - s
	if !isWordRune(runes[i]) {
		return word, at, false
	}
	from, to := i, i+1
	for from > 0 && isWordRune(runes[from-1]) {
		from--
	}
	for to < len(runes) && isWordRune(runes[to]) {
		to++
	}
	return [2]int{s + from, s + to}, at, true
}

// pointedRune finds a glyph, including punctuation covered by a diagnostic.
func (a *app) pointedRune(d *editor, g geometry, snap ui.TextSnapshot, x, y float32) (at int, ok bool) {
	if x < 0 || y < 0 || g.n == 0 {
		return
	}
	line := g.at(y)
	if g.hidden(line) || y < g.top(line) || y >= g.top(line+1) {
		return
	}
	s, e := snap.LineRange(line)
	text := strings.TrimRight(snap.Slice(s, e), "\r\n")
	runes := []rune(text)
	i := -1
	if l := g.laid(); l != nil {
		i = laidRuneAt(&d.lines, line, s, len(runes), x, y)
	} else {
		i = a.editorFont(d).runeAt(text, len(runes), x)
	}
	if i < 0 {
		return
	}
	return s + i, true
}

func (d *editor) hoverBuffer() *ui.TextBuffer {
	if s := d.pageView; s != nil {
		return s.buf
	}
	return d.buf
}

// diagnosticsAt is the diagnostics whose underline covers the rune in the view.
func diagnosticsAt(d *editor, at int) []diagnostic {
	snap := d.hoverBuffer().Snapshot()
	if at < 0 || at >= snap.Len() {
		return nil
	}
	l := snap.LineAt(at)
	ls, _ := snap.LineRange(l)
	text := snap.Line(l)
	var out []diagnostic
	origin := d.diagnosticOrigin()
	for dg := range d.diagnostics() {
		s, e, ok := diagnosticRangeInView(dg, origin)
		if !ok || l < s.Line || l > e.Line {
			continue
		}
		if from, to := diagSpan(s, e, l, text); at-ls >= from && at-ls < to {
			out = append(out, dg)
		}
	}
	return out
}

// laidRuneAt is the rune of line i, from rune s of the text and n runes
// long, whose glyph is at (x, y) where l laid the line out, -1 for none.
func laidRuneAt(l *editorLines, i, s, n int, x, y float32) int {
	if n == 0 {
		return -1
	}
	rows := l.Rows(i)
	k := 0
	for k+1 < len(rows) {
		if _, ry, _, ok := l.Caret(s + rows[k+1]); !ok || y < ry {
			break
		}
		k++
	}
	from, to := rows[k], n
	if k+1 < len(rows) {
		to = rows[k+1]
	}
	if from >= to {
		return -1
	}
	if x0, _, _, ok := l.Caret(s + from); !ok || x < x0 {
		return -1
	}
	// The last rune of the row that starts at or before x.
	lo, hi := from, to-1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if mx, _, _, _ := l.Caret(s + mid); mx <= x {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	// Past the line's end; a row the line wraps at ends where it goes on.
	if lo+1 < to || k+1 == len(rows) {
		if rx, _, _, _ := l.Caret(s + lo + 1); x >= rx {
			return -1
		}
	}
	return lo
}

// hoverKey scrolls a focused card of d by a key: a line with the arrows,
// a page with Page Up and Page Down, to its ends with Home and End. Any
// other key leaves it to the editor, which types or moves the caret and
// so closes the card.
func (a *app) hoverKey(d *editor, ev ui.InputEvent) bool {
	h := a.hover
	if h == nil || h.ed != d || !h.focused || ev.Mods != 0 {
		return false
	}
	line := a.font.lineH
	page := max(h.rect.H-line, line)
	var dy float32
	switch ev.Key {
	case ui.KeyUp:
		dy = -line
	case ui.KeyDown:
		dy = line
	case ui.KeyPageUp:
		dy = -page
	case ui.KeyPageDown:
		dy = page
	case ui.KeyHome:
		dy = -h.scroll.MaxY()
	case ui.KeyEnd:
		dy = h.scroll.MaxY()
	default:
		h.focused = false
		return false
	}
	// With the keys, at once, as a list's choice moves.
	h.scroll.ScrollTo(h.scroll.X(), max(0, min(h.scroll.Y()+dy, h.scroll.MaxY())))
	a.invalidate()
	return true
}

// hoverAnchor is where the rune h is of shows in the window, one pixel
// wide and its line high, and whether it shows: not folded, nor scrolled
// out of the editor's view.
func (a *app) hoverAnchor(h *hoverCard) (ui.Rect, bool) {
	d := h.ed
	view := d.lastView
	if view.H <= 0 || view.W <= 0 {
		return ui.Rect{}, false
	}
	snap := d.hoverBuffer().Snapshot()
	at := min(h.at, snap.Len())
	line := snap.LineAt(at)
	g := a.geometry(d, snap.LineCount())
	if g.hidden(line) {
		return ui.Rect{}, false
	}
	x, y, lineH := float32(0), g.top(line), a.font.lineH
	if g.laid() != nil {
		cx, cy, ch, ok := d.lines.Caret(at)
		if !ok {
			return ui.Rect{}, false
		}
		x, y, lineH = cx, cy, ch
	} else {
		if !h.xKnown {
			s, _ := snap.LineRange(line)
			h.x, h.xKnown = a.editorFont(d).width(snap.Slice(s, at)), true
		}
		x = h.x
	}
	r := ui.Rect{X: view.X + d.textX + x - d.hscroll.X(), Y: view.Y + editorPadY + y - d.vscroll.Y(), W: 1, H: lineH}
	if r.Y+r.H <= view.Y || r.Y >= view.Y+view.H || r.X < view.X || r.X > view.X+view.W {
		return r, false
	}
	return r, true
}

// hoverPlace is where a card goes for an anchor at, in an editor whose
// view is view in a window winW wide: its left, its width at most, its
// edge by the line (its bottom when above, its top when below), and the
// most it may be high. It goes above while the room there takes a card
// of hoverAbove or is more than below, and stays in the editor, in the
// window when the editor is narrower than a card can be.
func hoverPlace(at, view ui.Rect, winW, cardW float32) (x, w, edge, maxH float32, above bool) {
	w = min(hoverMaxW, max(view.W-2*hoverMargin, min(240, winW-2*hoverMargin)))
	if cardW <= 0 || cardW > w {
		cardW = w
	}
	left, right := view.X+hoverMargin, view.X+view.W-hoverMargin
	if right-left < cardW {
		left, right = hoverMargin, winW-hoverMargin
	}
	x = max(left, min(at.X, right-cardW))
	up := at.Y - hoverGap - (view.Y + hoverMargin)
	down := view.Y + view.H - hoverMargin - (at.Y + at.H + hoverGap)
	if above = up >= hoverAbove || up >= down; above {
		return x, w, at.Y - hoverGap, max(0, min(hoverMaxH, up)), true
	}
	return x, w, at.Y + at.H + hoverGap, max(0, min(hoverMaxH, down)), false
}

// hoverView draws the hover card while it goes, by what it is of.
func (a *app) hoverView() {
	c := ui.Current()
	ui.DynamicOn(func() *hoverCard { return a.shownHover(c) }, func(h *hoverCard) {
		if h != nil {
			a.hoverContent(h)
		}
	})
}

func (a *app) shownHover(c *ui.Context) *hoverCard {
	a.uiChanges()
	if a.rest.ed != nil && !a.editorIsShown(a.rest.ed) {
		a.dropRest()
	}
	h := a.hover
	if h == nil {
		return nil
	}
	if a.staleHover(h) {
		a.hover = nil
		return nil
	}
	if len(h.sig) == 0 && len(h.docs) == 0 && len(diagnosticsAt(h.ed, h.diagAt)) == 0 {
		a.hover = nil
		return nil
	}
	if h.waiting {
		if h.waitFrom.IsZero() {
			h.waitFrom = c.Now()
			c.After(readingShows, a.invalidate)
		}
		if c.Now().Sub(h.waitFrom) < readingShows {
			return nil
		}
		h.waiting = false
	}
	return h
}

func (a *app) hoverContent(h *hoverCard) {
	c := ui.Current()
	p, f := a.pal, a.font
	ui.Overlay(func() {
		box := a.floating(ui.Column().Key("hover-card").Style(style.Position(style.Absolute), style.Radius(8), style.Overflow(style.Clip)), false).
			Style(popIn).Role(ui.RoleTooltip).Label(locales.CmdGoHover())
		size := box.Size()
		type placement struct {
			x, w, edge, maxH float32
			winH             float32
			above, shown     bool
		}
		place := ui.NewMemo(func() placement {
			a.uiChanges()
			h.ed.hscroll.X()
			h.ed.vscroll.Y()
			win := c.Size().Get()
			at, shown := a.hoverAnchor(h)
			x, w, edge, maxH, above := hoverPlace(at, h.ed.lastView, win.Width, size.Get().Width)
			return placement{x, w, edge, maxH, win.Height, above, shown}
		})
		box.OnHover(func(over bool) { h.over = over; a.invalidate() }).Hidden(func() bool { return !place.Get().shown }).Style(style.Dynamic(func() style.Attr {
			at := place.Get()
			vertical := style.Top(at.edge)
			if at.above {
				vertical = style.Bottom(at.winH - at.edge)
			}
			return style.Of(style.Left(at.x), vertical, style.MaxWidth(at.w), style.MaxHeight(at.maxH))
		}), style.BorderColor(func() style.Color {
			a.uiChanges()
			if h.focused {
				return a.pal.accent
			}
			return a.pal.border
		}))
		ui.Watch(func() ui.Rect {
			at, measured := place.Get(), size.Get()
			if !at.shown {
				return ui.Rect{}
			}
			y := at.edge
			if at.above {
				y -= measured.Height
			}
			return ui.Rect{X: at.x, Y: y, W: measured.Width, H: measured.Height}
		}, func(r, _ ui.Rect) { h.rect = r })
		box.Children(func() {
			ui.ScrollView().Key("hover-scroll").TrackScroll(h.scroll).Children(func() {
				diags := ui.NewMemoFunc(func() []diagnostic { a.uiChanges(); return diagnosticsAt(h.ed, h.diagAt) }, slices.Equal)
				ui.Dynamic(func() { a.hoverDiagnosticsView(diags.Get(), len(h.sig)+len(h.docs) > 0) })
				if len(h.sig) > 0 {
					col := ui.Column().Key("hover-sig").Style(style.Gap(4), style.Padding(8, 12), style.Background(p.editor))
					if len(h.docs) > 0 {
						col.Style(style.BorderWidth(0, 0, 1, 0), style.BorderColor(p.border))
					}
					col.Children(func() {
						for k, b := range h.sig {
							var spans []ui.Span
							for _, r := range b.runs {
								spans = append(spans, a.markdownSpan(r, p.text, f.size, true))
							}
							ui.Spans(spans).Key(k).Style(style.FontSize(f.size)).Selectable()
						}
					})
				}
				if len(h.docs) > 0 {
					ui.Column().Key("hover-docs").Style(style.Padding(8, 12)).Children(func() {
						a.markdownBlocksView("hover-docs", h.docs, a.settings.FontSize)
					})
				}
			})
		})
		closeCard := func() {
			if h.auto {
				a.hushRest()
			}
			a.hover = nil
			a.changed()
		}
		box.OnPressOutside(closeCard).OverlayShortcut(0, ui.KeyEscape, closeCard).OnShortcut(0, ui.KeyEscape, closeCard)
	})
}

func (a *app) hoverDiagnosticsView(diags []diagnostic, separated bool) {
	if len(diags) == 0 {
		return
	}
	col := ui.Column().Key("hover-diagnostics").Style(style.Gap(8), style.Padding(8, 12))
	if separated {
		col.Style(style.BorderWidth(0, 0, 1, 0), style.BorderColor(a.pal.border))
	}
	col.Children(func() {
		for i, dg := range diags {
			source := dg.source
			if dg.Code != "" {
				source = strings.TrimSpace(source + " (" + dg.Code + ")")
			}
			ui.Row().Key(i).Style(style.Gap(8), style.Align(style.Start)).Children(func() {
				ui.Column().Key("text").Style(style.Gap(4), style.Grow(1), style.Shrink(1)).Children(func() {
					ui.Text(dg.Message).Style(style.FontSize(a.font.size), style.TextColor(a.pal.diagColor(dg.Severity))).Selectable()
					if source != "" {
						ui.Text(source).Style(style.FontSize(11), style.TextColor(a.pal.muted)).Selectable()
					}
				})
				a.smallButton(iconCopy(), locales.CopyDiagnostic()).KeepFocus().OnClick(func() {
					text := dg.Message
					if source != "" {
						text += "\n" + source
					}
					a.services.Clipboard().SetText(text)
					a.tell(note{message: locales.CopiedDiagnostic()})
				})
			})
		}
	})
}
