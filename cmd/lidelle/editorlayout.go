package main

import (
	"slices"
	"sort"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// editorRange is the source styling and inline geometry contributed by the
// editor and Markdown Live Preview. Offsets remain in the document's runes.
type editorRange struct {
	Start, End                               int
	Color                                    style.Color
	Weight                                   int
	Family                                   string
	Size                                     float32
	Italic, Underline, Strikethrough         bool
	DecorationColor, Background              style.Color
	Radius                                   float32
	Hidden                                   bool
	ObjectWidth, ObjectHeight, ObjectDescent float32
}

type editorBlock struct {
	First, Last int
	Height      float32
}

type editorGap struct {
	Para   int
	Height float32
}

type editorLineLayout interface {
	Count() int
	Top(int) float32
	At(float32) int
	Rows(int) []int
}

// editorLines lets paged editors use the native text area's geometry while
// source editors use their own line model.
type editorLines struct {
	native ui.TextLines
	source *editorLayout
}

func (l *editorLines) Count() int {
	if l.source != nil {
		return l.source.Count()
	}
	return l.native.Count()
}
func (l *editorLines) Top(i int) float32 {
	if l.source != nil {
		return l.source.Top(i)
	}
	return l.native.Top(i)
}
func (l *editorLines) At(y float32) int {
	if l.source != nil {
		return l.source.At(y)
	}
	return l.native.At(y)
}
func (l *editorLines) Rows(i int) []int { return l.AppendRows(nil, i) }
func (l *editorLines) AppendRows(dst []int, i int) []int {
	if l.source != nil {
		return l.source.appendRows(dst, i)
	}
	return l.native.AppendRows(dst, i)
}
func (l *editorLines) Caret(i int) (x, y, h float32, ok bool) {
	if l.source != nil {
		return l.source.caret(i)
	}
	return 0, 0, 0, false
}

type editorLayout struct {
	snap               ui.TextSnapshot
	font               codeFont
	width              float32
	ranges             []editorRange
	visibleRanges      []editorRange
	blocks, nextBlocks []editorBlock
	gaps, nextGaps     []editorGap
	// heightDelta is a sparse Fenwick tree holding measurements relative
	// to the default line height. Undrawn lines have no allocations.
	heightDelta map[int]float32
	measured    map[int]float32
	paragraphs  map[int]editorParagraph
	composition editorComposition
}

type editorParagraph struct {
	ranges      []editorRange
	rows        []int
	height      float32
	caret       func(int) (float32, float32, float32)
	indexAt     func(float32, float32) int
	markedCaret func(int) (float32, float32, float32)
	markedIndex func(float32, float32) (int, bool)
	selection   func(int, int) []ui.Rect
	paint       func(*ui.Painter, float32, float32, style.Color, func(*ui.Painter, int, ui.Rect))
}

func (l *editorLayout) configure(snap ui.TextSnapshot, f codeFont, width float32) {
	if l.snap.Version() != snap.Version() || l.font != f || l.width != width || l.paragraphs == nil {
		l.paragraphs = make(map[int]editorParagraph)
		l.heightDelta = make(map[int]float32)
		l.measured = make(map[int]float32)
	}
	l.snap, l.font, l.width = snap, f, width
}

func (l *editorLayout) Count() int { return l.snap.LineCount() }

func (l *editorLayout) Top(i int) float32 {
	i = min(max(i, 0), l.Count())
	y := float32(i) * max(l.font.lineH, 1)
	for _, b := range l.blocks {
		if i <= b.First {
			break
		}
		y += b.Height - float32(min(i-1, b.Last)-b.First+1)*max(l.font.lineH, 1)
	}
	for _, g := range l.gaps {
		if i <= g.Para {
			break
		}
		if _, blocked := l.block(g.Para); !blocked {
			y += g.Height
		}
	}
	for ; i > 0; i -= i & -i {
		y += l.heightDelta[i]
	}
	return y
}

func (l *editorLayout) At(y float32) int {
	return min(l.Count()-1, sort.Search(l.Count(), func(i int) bool { return l.Top(i+1) > y }))
}

func (l *editorLayout) block(line int) (editorBlock, bool) {
	i := sort.Search(len(l.blocks), func(i int) bool { return l.blocks[i].Last >= line })
	if i < len(l.blocks) && l.blocks[i].First <= line {
		return l.blocks[i], true
	}
	return editorBlock{}, false
}

func (l *editorLayout) gap(line int) float32 {
	i := sort.Search(len(l.gaps), func(i int) bool { return l.gaps[i].Para >= line })
	if i < len(l.gaps) && l.gaps[i].Para == line {
		return l.gaps[i].Height
	}
	return 0
}

func (l *editorLayout) addBlock(b editorBlock) {
	if b.First < 0 || b.Last < b.First || b.First >= l.Count() {
		return
	}
	b.Last = min(b.Last, l.Count()-1)
	i := sort.Search(len(l.nextBlocks), func(i int) bool { return l.nextBlocks[i].Last >= b.First })
	if i < len(l.nextBlocks) && l.nextBlocks[i].First <= b.Last {
		return
	}
	l.nextBlocks = slices.Insert(l.nextBlocks, i, b)
}

func (l *editorLayout) addGap(g editorGap) {
	if g.Para < 0 || g.Height <= 0 {
		return
	}
	i := sort.Search(len(l.nextGaps), func(i int) bool { return l.nextGaps[i].Para >= g.Para })
	if i < len(l.nextGaps) && l.nextGaps[i].Para == g.Para {
		return
	}
	l.nextGaps = slices.Insert(l.nextGaps, i, g)
}

func (l *editorLayout) commit() {
	if !slices.Equal(l.blocks, l.nextBlocks) {
		l.blocks, l.nextBlocks = l.nextBlocks, l.blocks[:0]
		clear(l.heightDelta)
		clear(l.measured)
		for i, p := range l.paragraphs {
			l.measure(i, p.height)
		}
	} else {
		l.nextBlocks = l.nextBlocks[:0]
	}
	l.gaps, l.nextGaps = l.nextGaps, l.gaps[:0]
	l.ranges, l.visibleRanges = l.visibleRanges, l.ranges[:0]
}

func (l *editorLayout) measure(i int, h float32) {
	if _, blocked := l.block(i); blocked {
		return
	}
	delta := h - max(l.font.lineH, 1)
	diff := delta - l.measured[i]
	if diff == 0 {
		return
	}
	l.measured[i] = delta
	for j := i + 1; j <= l.Count(); j += j & -j {
		l.heightDelta[j] += diff
	}
}

func (l *editorLayout) appendRows(dst []int, i int) []int {
	if _, blocked := l.block(i); blocked {
		return append(dst, 0)
	}
	if p := l.paragraph(i); len(p.rows) > 0 {
		return append(dst, p.rows...)
	}
	return append(dst, 0)
}

func (l *editorLayout) caret(at int) (x, y, h float32, ok bool) {
	if l.font.size <= 0 {
		return 0, 0, 0, false
	}
	at = min(max(at, 0), l.snap.Len())
	i := l.snap.LineAt(at)
	if b, blocked := l.block(i); blocked {
		return 0, l.Top(b.First), max(l.font.lineH, 1), true
	}
	start, _ := l.snap.LineRange(i)
	p := l.paragraph(i)
	if p.caret == nil {
		return 0, l.Top(i) + l.gap(i), l.font.lineH, true
	}
	x, y, h = p.caret(at - start)
	return x, y + l.Top(i) + l.gap(i), h, true
}

func (l *editorLayout) indexAt(x, y float32) int {
	i := l.At(y)
	start, _ := l.snap.LineRange(i)
	if _, blocked := l.block(i); blocked {
		return start
	}
	p := l.paragraph(i)
	if p.indexAt == nil {
		return start
	}
	return start + p.indexAt(x, y-l.Top(i)-l.gap(i))
}

func (l *editorLayout) verticalIndex(at int, x float32, down bool) int {
	line := l.snap.LineAt(at)
	start, _ := l.snap.LineRange(line)
	p := l.paragraph(line)
	if len(p.rows) == 0 {
		return at
	}
	row := sort.Search(len(p.rows), func(i int) bool { return p.rows[i] > at-start }) - 1
	if down {
		row++
		if row >= len(p.rows) {
			line++
			row = 0
		}
	} else {
		row--
		if row < 0 {
			line--
		}
	}
	if line < 0 || line >= l.Count() {
		return at
	}
	start, _ = l.snap.LineRange(line)
	p = l.paragraph(line)
	if len(p.rows) == 0 {
		return start
	}
	if row < 0 {
		row = len(p.rows) - 1
	}
	_, y, h := p.caret(p.rows[row])
	return start + p.indexAt(x, y+h/2)
}

func (l *editorLayout) paragraph(i int) editorParagraph {
	if i < 0 || i >= l.Count() || l.font.size <= 0 {
		return editorParagraph{}
	}
	start, end := l.snap.LineRange(i)
	var ranges []editorRange
	for _, r := range l.ranges {
		if r.End > start && r.Start < end {
			r.Start, r.End = max(0, r.Start-start), min(end, r.End)-start
			ranges = append(ranges, r)
		}
	}
	marked := l.composition.active() && l.composition.from >= start && l.composition.from <= end
	if p, ok := l.paragraphs[i]; ok && !marked && slices.Equal(p.ranges, ranges) {
		return p
	}

	value := l.snap.Slice(start, end)
	p := l.shapeParagraph(value, ranges, start, end, marked)
	l.measure(i, p.height)
	if !marked {
		if len(l.paragraphs) >= 4096 {
			clear(l.paragraphs)
		}
		l.paragraphs[i] = p
	}
	return p
}

func (l *editorLayout) shapeParagraph(value string, ranges []editorRange, start, end int, marked bool) editorParagraph {
	n := end - start
	stops := []int{0, n}
	for _, r := range ranges {
		stops = append(stops, r.Start, r.End)
	}
	var markFrom, markLength, markRemoved int
	if marked {
		markFrom = l.composition.from - start
		markRemoved = min(max(l.composition.to-start, markFrom), n) - markFrom
		markLength = utf8.RuneCountInString(l.composition.text)
		stops = append(stops, markFrom, markFrom+markRemoved)
	}
	// Tabs remain one rune in the layout so selections and input-method
	// ranges can continue using the original document offsets.
	runes := []rune(value)
	hasTabs := false
	for off, rn := range runes {
		if rn == '\t' {
			hasTabs = true
			stops = append(stops, off, off+1)
		}
	}
	slices.Sort(stops)
	stops = slices.Compact(stops)
	spans := make([]ui.Span, 0, len(stops))
	var objects []struct {
		at         int
		rangeStyle editorRange
	}
	x := float32(0)
	for k, z := range stops {
		if k > 0 {
			from := stops[k-1]
			if !marked || from < markFrom || z > markFrom+markRemoved {
				raw := string(runes[from:z])
				look := editorRange{}
				for _, r := range ranges {
					if r.Start <= from && r.End >= z {
						combineEditorRange(&look, r)
					}
				}
				sp := editorSpan(raw, look)
				switch {
				case look.Hidden:
					sp.ObjectWidth = 1.0 / 4096
				case look.ObjectWidth > 0:
					for at := from; at < z; at++ {
						objects = append(objects, struct {
							at         int
							rangeStyle editorRange
						}{at, look})
					}
				case raw == "\t":
					sp.ObjectWidth = max(l.font.afterTab(x)-x, 1)
				}
				spans = append(spans, sp)
				if sp.ObjectWidth > 0 {
					x += sp.ObjectWidth * float32(z-from)
				} else if hasTabs {
					x = l.font.widthFrom(x, raw)
				}
			}
		}
		if marked && z == markFrom {
			spans = append(spans, ui.Span{Text: l.composition.text, Style: style.Underline(true)})
		}
	}
	if len(spans) == 0 {
		spans = append(spans, ui.Span{})
	}
	layout := ui.ShapeRichText(spans, style.Of(editorFontStyle(l.font.font()), style.LineHeight(l.font.lineH/l.font.size)), l.width)
	atLayout := func(off int) int {
		if !marked || off <= markFrom {
			return off
		}
		return max(markFrom+markLength, off+markLength-markRemoved)
	}
	inSource := func(off int) int {
		if !marked || off <= markFrom {
			return off
		}
		return min(max(off+markRemoved-markLength, markFrom), n)
	}
	rows := make([]int, 0, len(layout.Lines))
	for _, row := range layout.Lines {
		rows = append(rows, inSource(row.Start))
	}
	p := editorParagraph{ranges: ranges, rows: rows, height: max(layout.Height, l.font.lineH)}
	p.caret = func(off int) (float32, float32, float32) { return layout.Caret(atLayout(off)) }
	p.indexAt = func(x, y float32) int { return inSource(layout.IndexAt(x, y)) }
	if marked {
		p.markedCaret = func(off int) (float32, float32, float32) {
			return layout.Caret(markFrom + min(max(off, 0), markLength))
		}
		p.markedIndex = func(x, y float32) (int, bool) {
			off := layout.IndexAt(x, y) - markFrom
			return off, off >= 0 && off <= markLength
		}
	}
	p.selection = func(from, to int) []ui.Rect {
		r := layout.Selection(atLayout(from), atLayout(to))
		out := make([]ui.Rect, 0, len(r))
		for _, item := range r {
			out = append(out, ui.Rect{X: item.X, Y: item.Y, W: item.W, H: item.H})
		}
		return out
	}
	p.paint = func(pt *ui.Painter, x, y float32, c style.Color, drawObject func(*ui.Painter, int, ui.Rect)) {
		pt.TextSpans(layout, spans, x, y, c)
		if drawObject == nil {
			return
		}
		for _, obj := range objects {
			off, r := obj.at, obj.rangeStyle
			cx, cy, ch := layout.Caret(atLayout(off))
			// place inline objects relative to the row's baseline
			base := cy + ch
			for _, row := range layout.Lines {
				if row.Start <= atLayout(off) && atLayout(off) <= row.End {
					base = row.Baseline
					break
				}
			}
			drawObject(pt, start+off, ui.Rect{X: x + cx, Y: y + base - r.ObjectHeight, W: r.ObjectWidth, H: r.ObjectHeight + r.ObjectDescent})
		}
	}
	return p
}

func editorSpan(s string, r editorRange) ui.Span {
	var attrs []style.Attr
	if r.Color.IsSet() {
		attrs = append(attrs, style.TextColor(r.Color))
	}
	if r.Weight != 0 {
		attrs = append(attrs, style.FontWeight(style.Weight(r.Weight)))
	}
	if r.Family != "" {
		attrs = append(attrs, style.Font(r.Family))
	}
	if r.Size > 0 {
		attrs = append(attrs, style.FontSize(r.Size))
	}
	if r.Italic {
		attrs = append(attrs, style.Italic(true))
	}
	if r.Underline {
		attrs = append(attrs, style.Underline(true))
	}
	if r.Strikethrough {
		attrs = append(attrs, style.Strikethrough(true))
	}
	if r.DecorationColor.IsSet() {
		attrs = append(attrs, style.DecorationColor(r.DecorationColor))
	}
	if r.Background.IsSet() {
		attrs = append(attrs, style.Background(r.Background), style.Radius(r.Radius))
	}
	return ui.Span{Text: s, Style: style.Of(attrs...), ObjectWidth: r.ObjectWidth, ObjectHeight: r.ObjectHeight, ObjectDescent: r.ObjectDescent}
}

func combineEditorRange(base *editorRange, next editorRange) {
	if next.Color.IsSet() {
		base.Color = next.Color
	}
	if next.Weight != 0 {
		base.Weight = next.Weight
	}
	if next.Family != "" {
		base.Family = next.Family
	}
	if next.Size > 0 {
		base.Size = next.Size
	}
	base.Italic = base.Italic || next.Italic
	base.Underline = base.Underline || next.Underline
	base.Strikethrough = base.Strikethrough || next.Strikethrough
	base.Hidden = base.Hidden || next.Hidden
	if next.DecorationColor.IsSet() {
		base.DecorationColor = next.DecorationColor
	}
	if next.Background.IsSet() {
		base.Background, base.Radius = next.Background, next.Radius
	}
	if next.ObjectWidth > 0 {
		base.ObjectWidth, base.ObjectHeight, base.ObjectDescent = next.ObjectWidth, next.ObjectHeight, next.ObjectDescent
	}
}
