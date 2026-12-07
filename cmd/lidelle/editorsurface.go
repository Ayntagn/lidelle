package main

import (
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

// editorPointerMove is a move delivered by Element.OnPointer or
// OnPointerMove. Mouse buttons use the same coordinates as the presses
// passed to the editor's existing command dispatch.
const editorPointerMove ui.InputKind = 31

func pointerInput(ev ui.PointerEvent) ui.InputEvent {
	kind := editorPointerMove
	switch ev.Kind {
	case ui.PointerPress:
		kind = ui.InputPointerDown
	case ui.PointerRelease, ui.PointerCancel:
		kind = ui.InputPointerUp
	}
	return ui.InputEvent{Kind: kind, X: ev.X, Y: ev.Y, Button: ev.Button, Clicks: ev.Clicks, Mods: ev.Mods, Canceled: ev.Kind == ui.PointerCancel}
}

type editorComposition struct {
	from, to  int
	text      string
	selection ui.TextInputRange
	version   uint64
}

func (c editorComposition) active() bool { return c.text != "" }

type editorSurface struct {
	ui.Element
	content          ui.Element
	a                *app
	d                *editor
	layout           editorLayout
	lensGeometry     geometry
	composition      editorComposition
	anchor, caret    int
	dragging         bool
	dragWord         bool
	dragFrom, dragTo int
	goalX            float32
	goal             bool
	over             bool
	pointer          ui.Point
	left, contentW   float32
	scrollY          float32
	restoreLine      int
	paintScrollY     float32
	selectionColor   style.Color
	cursor           style.CursorShape
	width            *ui.Signal[style.Length]
	height           *ui.Signal[style.Length]
	frame            *ui.Signal[uint64]
	overlayFrame     *ui.Signal[uint64]
	overlay          liveOverlay
	nextOverlay      liveOverlay
	blameTip         *ui.Signal[string]
	blameText        string
	cellLayout       *ui.Signal[liveCellLayout]
	animateFrame     *ui.FrameLoop
	animating        bool
	behind, front    func(*ui.Painter, ui.Rect)
	drawObject       func(*ui.Painter, int, ui.Rect)
}

var _ ui.TextInputClient = (*editorSurface)(nil)

func (a *app) mountEditorSurface(d *editor) *editorSurface {
	c := ui.Current()
	d.areaKept = false
	s := &editorSurface{a: a, d: d, anchor: d.sel[0], caret: d.sel[1], width: ui.NewSignal(style.Fill),
		height: ui.NewSignal(style.Px(0)), frame: ui.NewSignal(uint64(0)), overlayFrame: ui.NewSignal(uint64(0)), blameTip: ui.NewSignal(""),
		cellLayout: ui.NewSignal(liveCellLayout{}), cursor: style.CursorText}
	d.lines.source = &s.layout
	s.animateFrame = ui.OnFrame(s.scrollDrag)
	s.animateFrame.Stop()
	s.Element = ui.ScrollView().Key("editor-text").Ref(&d.area).TrackScroll(d.vscroll).
		Style(style.Overflow(style.Scroll), style.Width(s.width), style.Height(style.Fill),
			style.Cursor(func() style.CursorShape { s.frame.Get(); return s.cursor })).
		Label(func() string { a.uiChanges(); return locales.EditorLabel(d.name()) }).
		Role(ui.RoleTextField).TextInputClient(s).
		ScrollbarInsets(style.Pad(barInset, barInset, barInset, 0)).
		Draw(s.paintBehind).DrawOver(s.paintFront).
		OnHover(func(on bool) { s.over, d.pointerOver = on, on; a.invalidate() }).
		OnPointerMove(func(x, y float32) {
			at := ui.Point{X: x, Y: y}
			if at != s.pointer {
				a.rest.hushed = false
			}
			s.pointer = at
			d.pointer = s.pointer
			a.editorKey(d, ui.InputEvent{Kind: editorPointerMove, X: x, Y: y, Button: -1, Mods: c.Modifiers()})
			a.invalidate()
		}).
		OnPointer(s.pointerEvent).
		OnScroll(func(ev ui.ScrollEvent) bool { return a.swipeSideways(d.hscroll, ev) }).
		ObserveInput(func(ev ui.InputEvent) {
			if ev.Kind == ui.InputText || ev.Kind == ui.InputCompose {
				a.editorKey(d, ev)
			}
		}).
		ContextMenu(func(m *ui.Menu) {
			a.pluginMenuItems(m, "editor/context", d.path, a.pluginContext("editor/context", d.document))
			m.EditItems()
			a.compareMenu(m, d)
			a.blameMenu(m, d)
		})
	if d.focusNext {
		s.AutoFocus(ui.FocusOptions{PreventScroll: true})
	}
	a.takeKeys(s.Element, placeEditor, func(ev ui.InputEvent) bool {
		if a.editorKey(d, ev) {
			a.invalidate()
			return true
		}
		if ev.Kind == ui.InputKeyDown {
			d.areaInput = true
			return s.key(ev)
		}
		return false
	})
	s.Children(func() {
		s.content = ui.Box().Style(style.Width(1), style.Height(s.height), style.NoShrink(true)).PassThrough(true)
	})
	a.blameTipView(s)
	ui.OnCleanup(func() {
		if d.lines.source == &s.layout {
			d.lines.source = nil
			d.requestFrame = nil
		}
	})
	return s
}

func (s *editorSurface) update() {
	if s.Composing() && s.composition.version != s.d.buf.Version() {
		s.composition = editorComposition{}
	}
	s.behind, s.front, s.drawObject = nil, nil, nil
	s.nextOverlay = liveOverlay{}
	s.lensGeometry = geometry{}
	s.cursor = style.CursorText
	s.blameText = ""
	s.selectionColor = style.Transparent
	l := &s.layout
	s.restoreLine = -1
	top := s.d.vscroll.Y()
	s.scrollY = top
	width, font, version := l.width, l.font, l.snap.Version()
	line := l.At(top - editorPadY)
	lineY := l.Top(line)
	s.a.refreshEditor(s.d, s)
	if !s.Valid() || s.d.vscroll == nil {
		return
	}
	l.commit()
	if s.contentW > 0 {
		s.width.Set(style.Px(s.contentW))
	} else {
		s.width.Set(style.Fill)
	}
	l.composition = s.composition
	if s.scrollY == top && version == l.snap.Version() && font.size != 0 && (width != l.width || font != l.font) {
		// Keep the first line in view when wrapping, resizing or changing fonts.
		s.scrollY += l.Top(line) - lineY
	}
	// Measurements of the lines just above the view move its content
	// offsets. Keep the row at the top instead of keeping its old offset.
	inside := float32(0)
	if line = s.restoreLine; line >= 0 {
		inside = editorPadY - s.d.hiddenOff
		if fraction := s.d.hiddenFraction; fraction > 0 {
			l.paragraph(line)
			inside += fraction * (l.Top(line+1) - l.Top(line))
		}
	} else {
		line = l.At(s.scrollY - editorPadY)
		inside = s.scrollY - l.Top(line)
	}
	view := s.d.scrollEl.Bounds()
	limit := inside + view.H + float32(rowSlack)*l.font.lineH
	for i := max(0, line-rowSlack); i < l.Count() && l.Top(i)-l.Top(line) < limit; i++ {
		if _, hidden := l.block(i); !hidden {
			l.paragraph(i)
		}
	}
	s.height.Set(style.Px(2*editorPadY + l.Top(l.Count())))
	y := max(0, l.Top(line)+inside)
	if y != top {
		s.d.vscroll.ScrollTo(0, y)
	}
	s.frame.Set(s.frame.Peek() + 1)
	for i := range s.nextOverlay.blocks {
		block := &s.nextOverlay.blocks[i]
		block.y = editorPadY + l.Top(block.first) - top + s.nextOverlay.key.size/2 + block.pad/2
	}
	if s.overlay.key != s.nextOverlay.key || !slices.EqualFunc(s.overlay.blocks, s.nextOverlay.blocks, func(a, b liveOverlayBlock) bool {
		a.embed, b.embed = nil, nil
		return a == b
	}) {
		s.overlay = s.nextOverlay
		s.overlayFrame.Set(s.overlayFrame.Peek() + 1)
	}
	s.blameTip.Set(s.blameText)
	if s.Focused() && isMarkdown(s.d.document) {
		old, open := s.a.wikiSug.q, s.a.wikiSug.open
		s.a.wikiFollow(s.d)
		if s.a.wikiSug.q != old || s.a.wikiSug.open != open {
			s.a.invalidate()
		}
	}
	if s.d.completionTyped || s.a.completion.ed == s.d {
		s.a.completionFollow(s.d)
	}
	if q := quickFixes[s.a]; q != nil && q.target.ed == s.d {
		s.a.followQuickFix(q)
	}
	s.Repaint()
}

func (s *editorSurface) animate() {
	s.animating = true
	if s.d.requestFrame != nil {
		s.d.requestFrame()
	}
}
func (s *editorSurface) PointerPosition() (float32, float32, bool) {
	return s.pointer.X, s.pointer.Y, s.over
}
func (s *editorSurface) Hovered() bool                                  { return s.over }
func (s *editorSurface) Draw(fn func(*ui.Painter, ui.Rect))             { s.behind = fn }
func (s *editorSurface) DrawOver(fn func(*ui.Painter, ui.Rect))         { s.front = fn }
func (s *editorSurface) DrawObjects(fn func(*ui.Painter, int, ui.Rect)) { s.drawObject = fn }
func (s *editorSurface) TextRanges(ranges ...editorRange) {
	s.layout.visibleRanges = append(s.layout.visibleRanges, ranges...)
}
func (s *editorSurface) TextGaps(gaps ...editorGap) {
	for _, g := range gaps {
		s.layout.addGap(g)
	}
}
func (s *editorSurface) TextBlocks(blocks ...editorBlock) {
	for _, b := range blocks {
		s.layout.addBlock(b)
	}
}
func (s *editorSurface) Composing() bool             { return s.composition.active() }
func (s *editorSurface) TextAnchorCaret() (int, int) { return s.anchor, s.caret }
func (s *editorSurface) setSelection(anchor, caret int) {
	n := s.d.buf.Len()
	s.anchor, s.caret = min(max(anchor, 0), n), min(max(caret, 0), n)
}

func (s *editorSurface) paintBehind(p *ui.Painter, r ui.Rect) {
	s.paintScrollY = s.Bounds().Y - s.content.Bounds().Y
	if s.behind != nil {
		s.behind(p, r)
	}
	top := s.paintScrollY
	lo, hi := min(s.anchor, s.caret), max(s.anchor, s.caret)
	for i := s.layout.At(top - editorPadY); i < s.layout.Count(); i++ {
		y := r.Y + editorPadY + s.layout.Top(i) + s.layout.gap(i) - top
		if y >= r.Y+r.H {
			break
		}
		if _, blocked := s.layout.block(i); blocked {
			continue
		}
		line := s.layout.paragraph(i)
		if line.paint == nil {
			continue
		}
		x := r.X + s.left
		start, end := s.layout.snap.LineRange(i)
		if lo < hi && s.selectionColor.IsSet() && hi >= start && lo <= end {
			for _, box := range line.selection(max(0, lo-start), min(end, hi)-start) {
				box.X += x
				box.Y += y
				p.Fill(box, s.selectionColor, 2)
			}
		}
		line.paint(p, x, y, s.a.pal.text, s.drawObject)
	}
}

func (s *editorSurface) paintFront(p *ui.Painter, r ui.Rect) {
	if s.front != nil {
		s.front(p, r)
	}
	if !s.Focused() || s.NoInputMethod() || s.anchor != s.caret && !s.Composing() {
		return
	}
	m, marked := s.marked(s.d.buf.Snapshot())
	at := s.caret
	if marked {
		at = m.from
	}
	if !s.lineInView(at, s.paintScrollY, r.H) {
		return
	}
	if !s.Composing() && !s.a.caretVisible(p) {
		return
	}
	x, y, h, ok := s.caretPosition(s.caret)
	if marked {
		x, y, h, ok = s.markedCaret(m, m.selection.End)
	}
	if ok {
		y += s.d.vscroll.Y() - s.paintScrollY
		p.Fill(ui.Rect{X: r.X + x, Y: r.Y + y, W: 1.5, H: h}, s.a.pal.cursor, 0)
	}
}

func (s *editorSurface) pointerEvent(ev ui.PointerEvent) {
	s.pointer = ui.Point{X: ev.X, Y: ev.Y}
	s.d.pointer = s.pointer
	s.a.inputActivity(ui.Current().Now())
	defer s.a.invalidate()
	d := s.d
	if ev.Kind == ui.PointerPress {
		d.pressing = true
	}
	if ev.Kind == ui.PointerRelease || ev.Kind == ui.PointerCancel {
		d.pressing = false
	}
	if s.a.editorKey(d, pointerInput(ev)) {
		return
	}
	if ev.Button != 0 {
		return
	}
	if ev.Kind == ui.PointerCancel || ev.Kind == ui.PointerRelease {
		s.dragging, d.selecting = false, false
		return
	}
	if ev.Kind == ui.PointerMove && !s.dragging {
		return
	}
	if s.Composing() {
		s.UnmarkText()
	}
	if d.pending != nil {
		s.setSelection(d.pending[0], d.pending[1])
		d.pending = nil
	}
	at := s.layout.indexAt(ev.X-s.left, ev.Y+s.d.vscroll.Y()-editorPadY)
	if ev.Kind == ui.PointerPress {
		s.Focus(ui.FocusOptions{PreventScroll: true})
		s.dragging, d.selecting, s.dragWord = true, true, ev.Clicks > 1
		s.dragFrom, s.dragTo = at, at
		switch {
		case ev.Clicks >= 3:
			s.dragFrom, s.dragTo = d.buf.Snapshot().LineRange(d.buf.Snapshot().LineAt(at))
		case ev.Clicks == 2:
			s.dragFrom, s.dragTo = wordAtCaret(d.buf.Snapshot(), at)
		case ev.Mods&ui.Shift != 0:
			s.dragFrom = s.anchor
		}
		s.setSelection(s.dragFrom, s.dragTo)
	} else {
		s.extendSelection(at)
		s.animateFrame.Start()
	}
	s.goal, d.areaInput = false, true
}

func (s *editorSurface) extendSelection(at int) {
	if s.dragWord {
		lo, hi := wordAtCaret(s.d.buf.Snapshot(), at)
		if at < s.dragFrom {
			s.setSelection(s.dragTo, lo)
		} else {
			s.setSelection(s.dragFrom, hi)
		}
	} else {
		s.setSelection(s.dragFrom, at)
	}
}

func (s *editorSurface) scrollDrag(frame ui.Frame) bool {
	if !s.dragging {
		return false
	}
	view := s.d.lastView
	x, y := s.pointer.X, s.pointer.Y
	dx, dy := x-clamp(x, s.d.hscroll.X(), s.d.hscroll.X()+view.W), y-clamp(y, 0, view.H)
	if dx == 0 && dy == 0 {
		return false
	}
	step := float32(frame.Delta.Seconds()) * 12
	oldX, oldY := s.d.hscroll.X(), s.d.vscroll.Y()
	toX, toY := clamp(oldX+dx*step, 0, s.d.hscroll.MaxX()), clamp(oldY+dy*step, 0, s.d.vscroll.MaxY())
	if toX == oldX && toY == oldY {
		return false
	}
	s.d.hscroll.ScrollTo(toX, 0)
	s.d.vscroll.ScrollTo(0, toY)
	s.extendSelection(s.layout.indexAt(x+toX-oldX-s.left, y+toY-editorPadY))
	s.d.areaInput = true
	s.a.invalidate()
	return true
}

func (s *editorSurface) key(ev ui.InputEvent) bool {
	if s.Composing() {
		return false
	}
	snap := s.d.buf.Snapshot()
	at := min(s.caret, snap.Len())
	to := at
	mods := ev.Mods &^ ui.Shift
	if mods == ui.Cmd {
		switch ev.Key {
		case ui.KeyC:
			return s.Command("copy", true)
		case ui.KeyV:
			return s.Command("paste", true)
		}
	}
	holdX := false
	switch ev.Key {
	case ui.KeyLeft, ui.KeyRight:
		dir := 1
		if ev.Key == ui.KeyLeft {
			dir = -1
		}
		switch {
		case s.anchor != s.caret && ev.Mods&ui.Shift == 0 && mods == 0:
			if dir < 0 {
				to = min(s.anchor, s.caret)
			} else {
				to = max(s.anchor, s.caret)
			}
		case mods == ui.Alt || !macKeys() && mods == ui.Ctrl:
			to = wordStep(snap, at, dir)
		case mods == ui.Super:
			lo, hi := snap.LineRange(snap.LineAt(at))
			if dir < 0 {
				to = lo
			} else {
				to = hi
			}
		default:
			to = s.boundary(snap, at, dir)
		}
	case ui.KeyUp, ui.KeyDown, ui.KeyPageUp, ui.KeyPageDown:
		x, y, h, _ := s.layout.caret(at)
		if !s.goal {
			s.goalX = x
		}
		dy := max(h, s.layout.font.lineH)
		if ev.Key == ui.KeyPageUp || ev.Key == ui.KeyPageDown {
			dy = max(dy, s.d.lastView.H-dy)
		}
		if ev.Key == ui.KeyUp || ev.Key == ui.KeyPageUp {
			dy = -dy
		}
		if mods == ui.Super {
			if dy < 0 {
				to = 0
			} else {
				to = snap.Len()
			}
		} else if ev.Key == ui.KeyUp || ev.Key == ui.KeyDown {
			to = s.layout.verticalIndex(at, s.goalX, dy > 0)
			holdX = true
		} else {
			to = s.layout.indexAt(s.goalX, y+h/2+dy)
			holdX = true
		}
	case ui.KeyHome, ui.KeyEnd:
		start, end := snap.LineRange(snap.LineAt(at))
		to = end
		if ev.Key == ui.KeyHome {
			to = start
		}
		if mods == ui.Ctrl {
			to = snap.Len()
			if ev.Key == ui.KeyHome {
				to = 0
			}
		}
	case ui.KeyBackspace, ui.KeyDelete:
		if s.ReadOnly() || s.NoInputMethod() {
			return false
		}
		start, end := min(s.anchor, at), max(s.anchor, at)
		if start == end {
			dir := 1
			if ev.Key == ui.KeyBackspace {
				dir = -1
			}
			edge := s.boundary(snap, at, dir)
			if mods == ui.Alt || mods == ui.Ctrl {
				edge = wordStep(snap, at, dir)
			}
			start, end = min(edge, at), max(edge, at)
		}
		s.replace(start, end, "")
		return true
	default:
		return false
	}
	anchor := to
	if ev.Mods&ui.Shift != 0 {
		anchor = s.anchor
	}
	s.goal = holdX
	s.setSelection(anchor, to)
	s.a.invalidate()
	return true
}

func (s *editorSurface) boundary(snap ui.TextSnapshot, at, dir int) int {
	start, end := snap.LineRange(snap.LineAt(at))
	if dir < 0 && at == start || dir > 0 && at == end {
		return min(max(at+dir, 0), snap.Len())
	}
	layout := ui.ShapeText(snap.Slice(start, end), editorFontStyle(s.layout.font.font()), 0)
	if dir < 0 {
		return start + layout.PreviousBoundary(at-start)
	}
	return start + layout.NextBoundary(at-start)
}

func (s *editorSurface) ReadOnly() bool      { return s.d.locked() || s.a.chording() }
func (s *editorSurface) NoInputMethod() bool { return s.a.prefs().Vim && s.d.vim.mode != vimInsert }

func (s *editorSurface) replace(start, end int, text string) {
	text = strings.ReplaceAll(strings.ReplaceAll(text, "\r\n", "\n"), "\r", "\n")
	start, end = min(max(start, 0), s.d.buf.Len()), min(max(end, 0), s.d.buf.Len())
	if start != end || text != "" {
		s.d.document.typist = s.d
		at := start + utf8.RuneCountInString(text)
		s.setSelection(start, end)
		s.d.buf.Replace(start, end, text)
		s.setSelection(at, at)
		s.goal = false
	}
	s.d.areaInput = true
	s.a.invalidate()
}

func (s *editorSurface) Command(name string, run bool) bool {
	canEdit := !s.ReadOnly() && !s.NoInputMethod()
	selected := s.anchor != s.caret || len(s.d.cursors) > 0
	switch name {
	case "copy":
		if run && selected {
			if !s.a.editorKey(s.d, ui.InputEvent{Kind: ui.InputCommand, Text: name}) {
				s.a.services.Clipboard().SetText(s.d.buf.Snapshot().Slice(min(s.anchor, s.caret), max(s.anchor, s.caret)))
			}
		}
		return selected
	case "cut":
		if run && canEdit && selected {
			s.a.queueEdit(s.d, s.a.cut)
		}
		return canEdit && selected
	case "paste":
		if run && canEdit {
			text := s.a.services.Clipboard().Text()
			s.a.detectPastedLanguage(s.d.document, text)
			if len(s.d.cursors) > 0 {
				s.a.queueEdit(s.d, func(d *editor) { s.a.pasteSpans(d, text) })
			} else {
				s.ReplaceText(nil, text)
			}
		}
		return canEdit
	case "selectAll":
		if run {
			s.a.queueEdit(s.d, selectAll)
		}
		return true
	case "undo", "redo":
		if run && canEdit {
			s.a.queueEdit(s.d, func(d *editor) {
				if name == "undo" {
					d.undo()
				} else {
					d.redo()
				}
			})
		}
		return canEdit
	case "delete":
		if run && canEdit && selected {
			s.ReplaceText(nil, "")
		}
		return canEdit && selected
	}
	return false
}

func (s *editorSurface) marked(snap ui.TextSnapshot) (editorComposition, bool) {
	m := s.composition
	return m, m.active() && m.version == snap.Version()
}

// editorVirtualRune maps a UTF-16 offset from the IME's text (including
// marked text) to the source. Positions within the mark map to its edge.
func editorVirtualRune(snap ui.TextSnapshot, m editorComposition, at int, end bool) int {
	start, z := snap.UTF16Offset(m.from), snap.UTF16Offset(m.to)
	n := ui.UTF16Len(m.text)
	if at < start {
		return snap.RuneOffset(at)
	}
	if at >= start+n {
		return snap.RuneOffset(at + z - start - n)
	}
	if end {
		return m.to
	}
	return m.from
}

func (s *editorSurface) TextForRange(r ui.TextInputRange) (string, ui.TextInputRange) {
	snap := s.d.buf.Snapshot()
	m, ok := s.marked(snap)
	if !ok {
		return snap.TextForRange(r)
	}
	start, z := snap.UTF16Offset(m.from), snap.UTF16Offset(m.to)
	end := start + ui.UTF16Len(m.text)
	limit := snap.UTF16Len() + end - z
	at, to := min(max(r.Start, 0), limit), min(max(r.End, 0), limit)
	to = max(at, to)
	var out strings.Builder
	if at < start {
		text, got := snap.TextForRange(ui.TextInputRange{Start: at, End: min(to, start)})
		at = got.Start
		if to <= start {
			to = got.End
		}
		out.WriteString(text)
	}
	if from, toMark := max(at, start), min(to, end); from < toMark {
		b0, b1 := ui.UTF16ByteOffset(m.text, from-start), ui.UTF16ByteOffset(m.text, toMark-start)
		if at >= start {
			at = start + ui.UTF16Len(m.text[:b0])
		}
		if to <= end {
			to = start + ui.UTF16Len(m.text[:b1])
		}
		out.WriteString(m.text[b0:b1])
	}
	if to > end {
		text, got := snap.TextForRange(ui.TextInputRange{Start: max(at, end) + z - end, End: to + z - end})
		if at >= end {
			at = got.Start + end - z
		}
		to = got.End + end - z
		out.WriteString(text)
	}
	return out.String(), ui.TextInputRange{Start: at, End: to}
}

func (s *editorSurface) Selection() ui.TextInputSelection {
	snap := s.d.buf.Snapshot()
	if m, ok := s.marked(snap); ok {
		at := snap.UTF16Offset(m.from)
		return ui.TextInputSelection{Range: ui.TextInputRange{Start: at + m.selection.Start, End: at + m.selection.End}}
	}
	a, b := snap.UTF16Offset(s.anchor), snap.UTF16Offset(s.caret)
	return ui.TextInputSelection{Range: ui.TextInputRange{Start: min(a, b), End: max(a, b)}, Reversed: b < a}
}

func (s *editorSurface) MarkedRange() (ui.TextInputRange, bool) {
	snap := s.d.buf.Snapshot()
	m, ok := s.marked(snap)
	if !ok {
		return ui.TextInputRange{}, false
	}
	at := snap.UTF16Offset(m.from)
	return ui.TextInputRange{Start: at, End: at + ui.UTF16Len(m.text)}, true
}

func (s *editorSurface) replacement(r *ui.TextInputRange) (int, int) {
	snap := s.d.buf.Snapshot()
	if m, ok := s.marked(snap); ok {
		if r == nil {
			return m.from, m.to
		}
		return editorVirtualRune(snap, m, r.Start, false), editorVirtualRune(snap, m, r.End, true)
	}
	if r == nil {
		return min(s.anchor, s.caret), max(s.anchor, s.caret)
	}
	return snap.RuneOffset(r.Start), snap.RuneOffset(r.End)
}

func (s *editorSurface) ReplaceText(r *ui.TextInputRange, text string) {
	if s.ReadOnly() || s.NoInputMethod() {
		return
	}
	start, end := s.replacement(r)
	s.composition = editorComposition{}
	s.replace(start, end, text)
}

func (s *editorSurface) SetMarkedText(r *ui.TextInputRange, text string, sel ui.TextInputRange) {
	if s.ReadOnly() || s.NoInputMethod() {
		return
	}
	if text == "" {
		m, marked := s.marked(s.d.buf.Snapshot())
		s.composition = editorComposition{}
		if marked && s.d.snippet != nil && m.from != m.to {
			s.replace(m.from, m.to, "")
		} else {
			s.d.held = false
		}
	} else {
		start, end := s.replacement(r)
		if s.d.snippet != nil && !s.d.held {
			s.d.held, s.d.heldSel = true, s.d.sel
		}
		n := ui.UTF16Len(text)
		sel.Start, sel.End = min(max(sel.Start, 0), n), min(max(sel.End, 0), n)
		s.composition = editorComposition{from: start, to: end, text: text, selection: sel, version: s.d.buf.Version()}
	}
	s.d.areaInput = true
	s.a.invalidate()
}

func (s *editorSurface) UnmarkText() {
	if m, ok := s.marked(s.d.buf.Snapshot()); ok {
		s.ReplaceText(nil, m.text)
	}
}

func (s *editorSurface) caretPosition(at int) (x, y, h float32, ok bool) {
	x, y, h, ok = s.layout.caret(at)
	return x + s.left, y + editorPadY - s.d.vscroll.Y(), h, ok
}

func (s *editorSurface) markedCaret(m editorComposition, units int) (x, y, h float32, ok bool) {
	line := s.layout.snap.LineAt(m.from)
	p := s.layout.paragraph(line)
	if p.markedCaret == nil {
		return s.caretPosition(m.from)
	}
	at := utf8.RuneCountInString(m.text[:ui.UTF16ByteOffset(m.text, units)])
	x, y, h = p.markedCaret(at)
	return x + s.left, y + s.layout.Top(line) + s.layout.gap(line) + editorPadY - s.d.vscroll.Y(), h, true
}

func (s *editorSurface) lineInView(at int, top, height float32) bool {
	// Shaping a paragraph for an offscreen caret can move the viewport
	// after its scroll position has been restored.
	line := s.layout.snap.LineAt(at)
	return editorPadY+s.layout.Top(line+1) > top && editorPadY+s.layout.Top(line) < top+height
}

func (s *editorSurface) BoundsForRange(r ui.TextInputRange) (ui.Rect, ui.TextInputRange, bool) {
	snap := s.d.buf.Snapshot()
	at := snap.RuneOffset(r.Start)
	m, marked := s.marked(snap)
	mark := -1
	if marked {
		markStart := snap.UTF16Offset(m.from)
		if off := r.Start - markStart; off >= 0 && off <= ui.UTF16Len(m.text) {
			at, mark = m.from, off
		} else {
			at = editorVirtualRune(snap, m, r.Start, false)
		}
	}
	if !s.lineInView(at, s.d.vscroll.Y(), s.d.lastView.H) {
		return ui.Rect{}, ui.TextInputRange{}, false
	}
	var x, y, h float32
	var ok bool
	if mark >= 0 {
		x, y, h, ok = s.markedCaret(m, mark)
	} else {
		x, y, h, ok = s.caretPosition(at)
	}
	if !ok || y+h < 0 || y > s.d.lastView.H {
		return ui.Rect{}, ui.TextInputRange{}, false
	}
	return ui.Rect{X: x, Y: y, W: 1, H: h}, ui.TextInputRange{Start: r.Start, End: r.Start}, true
}

func (s *editorSurface) IndexForPoint(p ui.Point) (int, bool) {
	x, y := p.X-s.left, p.Y+s.d.vscroll.Y()-editorPadY
	at := s.layout.indexAt(x, y)
	snap := s.d.buf.Snapshot()
	index := snap.UTF16Offset(at)
	if m, ok := s.marked(snap); ok {
		line := snap.LineAt(m.from)
		if s.layout.At(y) == line {
			lineLayout := s.layout.paragraph(line)
			if lineLayout.markedIndex != nil {
				if off, in := lineLayout.markedIndex(x, y-s.layout.Top(line)-s.layout.gap(line)); in {
					return snap.UTF16Offset(m.from) + ui.UTF16Len(m.text[:byteAtRune(m.text, off)]), true
				}
			}
		}
		if at >= m.to {
			index += ui.UTF16Len(m.text) - (snap.UTF16Offset(m.to) - snap.UTF16Offset(m.from))
		}
	}
	return index, true
}

func (s *editorSurface) SetTextSelection(r ui.TextInputRange) {
	if s.Composing() {
		s.UnmarkText()
	}
	snap := s.d.buf.Snapshot()
	s.setSelection(snap.RuneOffset(r.Start), snap.RuneOffset(r.End))
	s.d.areaInput = true
	s.a.invalidate()
}
