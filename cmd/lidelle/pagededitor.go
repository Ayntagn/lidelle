package main

import (
	"context"
	"errors"
	"io"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/highlight"
	"lidelle/internal/kernel/syntax"
	"lidelle/internal/kernel/text"
	"lidelle/internal/linediff"
	"lidelle/internal/pagedtext"
	"lidelle/locales"
)

const viewportBytes = 32 << 10

type pagedEditor struct {
	window          pagedtext.Page
	buf             *ui.TextBuffer
	bufVersion      uint64
	version         uint64
	line, column    int
	utf16Column     int
	normalizedStart int64
	sel             [2]int64
	placed, reveal  bool
	err             error
	lexer           *highlight.Highlighter
	colors          colorCache
	lex             []ui.TextRange
	lexPal          *palette
	lexVersion      uint64
	lexFirst        int
	lexLast         int
	lexLanguage     text.LanguageID
	lexRows         []pagedSyntaxRow
	widths          [64]pagedLineWidth
}

type pagedSyntaxRow struct {
	text          string
	before, after syntax.LineState
	tokens        []syntax.Token
}

type pagedLineWidth struct {
	version uint64
	line    int
	tabs    int
	columns int
}

func (s *pagedEditor) lineColumns(snap ui.TextSnapshot, line int) int {
	hint := &s.widths[line%len(s.widths)]
	tabs := tabWidth()
	if hint.version != snap.Version() || hint.line != line+1 || hint.tabs != tabs {
		*hint = pagedLineWidth{snap.Version(), line + 1, tabs, columns(snap.Line(line))}
	}
	return hint.columns
}

func (d *editor) closePagedView() {
	if s := d.pageView; s != nil && s.lexer != nil {
		s.lexer.Close()
	}
	d.pageView = nil
}

func (d *editor) pagedView() *pagedEditor {
	if d.pageView == nil {
		start := d.paged.TextStart()
		d.pageView = &pagedEditor{buf: ui.NewTextBuffer(""), sel: [2]int64{start, start}, reveal: true}
	}
	return d.pageView
}

// loadPagedWindow keeps only the editor viewport in MyGo's rope. The
// shared model is authoritative for dirty state, navigation and history.
func (d *editor) loadPagedWindow(offset int64) error {
	s := d.pagedView()
	ctx := context.Background()
	window, err := d.paged.ReadWindow(ctx, offset, viewportBytes)
	if err != nil {
		return err
	}
	line, col, utf16Col, start, err := d.paged.Coordinates(ctx, window.Start)
	if err != nil {
		return err
	}
	s.window = window
	s.line, s.column, s.normalizedStart = int(line), int(col), start
	s.utf16Column = int(utf16Col)
	s.version = d.paged.Version()
	s.buf.Set(window.Text)
	s.bufVersion = s.buf.Version()
	s.placed = false
	return nil
}

func (d *editor) syncPagedWindow() error {
	s := d.pagedView()
	if s.version == d.paged.Version() {
		return nil
	}
	start := d.paged.MapOffset(s.window, s.window.Start)
	if s.version != 0 {
		for i, off := range s.sel {
			s.sel[i] = d.paged.MapOffset(s.window, off)
		}
	}
	return d.loadPagedWindow(start)
}

func (d *editor) pagedLocalSelection() [2]int {
	s := d.pagedView()
	var sel [2]int
	for i, off := range s.sel {
		at, _ := s.window.LogicalOffset(min(max(off, s.window.Start), s.window.End))
		sel[i] = utf8.RuneCountInString(s.window.Text[:at])
	}
	return sel
}

func (d *editor) placePagedSelection(sel [2]int64) error {
	s := d.pagedView()
	if err := d.syncPagedWindow(); err != nil {
		return err
	}
	for i, off := range sel {
		sel[i] = min(max(off, d.paged.TextStart()), d.paged.Size())
	}
	if sel[1] < s.window.Start || sel[1] > s.window.End || sel[0] < s.window.Start || sel[0] > s.window.End {
		ctx := context.Background()
		line, _, err := d.paged.Position(ctx, min(sel[0], sel[1]))
		if err != nil {
			return err
		}
		start, err := d.paged.LineOffset(ctx, max(0, line-3))
		if err != nil {
			return err
		}
		// A single very long line can extend over many viewports.
		if sel[1]-start >= viewportBytes {
			start = max(start, sel[1]-viewportBytes/3)
		}
		if err := d.loadPagedWindow(start); err != nil {
			return err
		}
		d.vscroll.ScrollTo(0, 0)
		d.hscroll.ScrollTo(0, 0)
	}
	s.sel, s.placed, s.reveal = sel, false, true
	d.sel = d.pagedLocalSelection()
	d.caret = d.sel[1]
	return nil
}

func (d *editor) pagedVisibleNormalizedRange() (start, end int64) {
	if s := d.pageView; s != nil && s.version == d.paged.Version() {
		return s.normalizedStart, s.normalizedStart + int64(len(s.window.Text))
	}
	return 0, 0
}

func (d *editor) flushPagedEdit() error {
	s := d.pageView
	if s == nil || s.buf.Version() == s.bufVersion {
		return nil
	}
	value := s.buf.String()
	old := s.window.Text
	from, to, replacement := pagedChange(old, value)
	selection := d.pagedLocalSelection()
	// The native viewport only sees the intersection of a global selection.
	// If it was replaced, also replace the selected bytes outside the view.
	if lo, hi := min(s.sel[0], s.sel[1]), max(s.sel[0], s.sel[1]); lo < s.window.Start || hi > s.window.End {
		snap := ui.NewTextBuffer(old).Snapshot()
		prefix := snap.Slice(0, min(selection[0], selection[1]))
		suffix := snap.Slice(max(selection[0], selection[1]), snap.Len())
		if len(value) >= len(prefix)+len(suffix) && strings.HasPrefix(value, prefix) && strings.HasSuffix(value, suffix) {
			replacement := value[len(prefix) : len(value)-len(suffix)]
			ctx := context.Background()
			start, err := d.paged.NormalizedOffset(ctx, lo)
			if err != nil {
				return err
			}
			end, err := d.paged.NormalizedOffset(ctx, hi)
			if err != nil {
				return err
			}
			s.bufVersion = s.buf.Version()
			if _, err := d.paged.Apply([]pagedtext.Edit{{Span: text.Span{Start: int(start), End: int(end)}, Text: replacement}}); err != nil {
				return err
			}
			return d.pagedAfterEdit(start + pagedNormalizedLen(replacement))
		}
	}
	previous := s.bufVersion
	s.bufVersion = s.buf.Version()
	if from == to && replacement == "" {
		return nil
	}
	// Let the window's end move a little as the user types. Keep its
	// bounds close to the normal size so scrolling still works in pages.
	var window pagedtext.Page
	var changed bool
	var err error
	bytesAfter := s.window.End - s.window.Start + int64(len(value)-len(old))
	if bytesAfter <= viewportBytes+pagedtext.WindowEditSlack &&
		(s.window.EOF || bytesAfter >= viewportBytes-pagedtext.WindowEditSlack) {
		window, changed, err = d.paged.ReplaceWindow(s.window, from, to, value)
	} else {
		changed, err = d.paged.Replace(s.window, from, to, replacement)
	}
	if err != nil {
		_ = d.syncPagedWindow()
		return err
	}
	if window.Text != "" {
		s.window, s.version = window, s.version+1
		offset := from + len(replacement)
		caret := utf8.RuneCountInString(value[:offset])
		dirty := s.buf.Snapshot().LineAt(caret)
		for i := range s.widths {
			hint := &s.widths[i]
			if hint.version == previous && hint.line != dirty+1 {
				hint.version = s.bufVersion
			}
		}
		at, _ := window.PhysicalOffset(offset)
		s.sel, s.placed, s.reveal = [2]int64{at, at}, false, true
		d.sel, d.caret = [2]int{caret, caret}, caret
		return nil
	}
	if changed {
		return d.pagedAfterEdit(s.normalizedStart + int64(from) + pagedNormalizedLen(replacement))
	}
	return nil
}

func pagedChange(before, after string) (from, to int, replacement string) {
	for from < min(len(before), len(after)) && before[from] == after[from] {
		from++
	}
	for from > 0 && (from < len(before) && !utf8.RuneStart(before[from]) || from < len(after) && !utf8.RuneStart(after[from])) {
		from--
	}
	suffix := 0
	for suffix < min(len(before), len(after))-from && before[len(before)-1-suffix] == after[len(after)-1-suffix] {
		suffix++
	}
	for suffix > 0 && (!utf8.RuneStart(before[len(before)-suffix]) || !utf8.RuneStart(after[len(after)-suffix])) {
		suffix--
	}
	return from, len(before) - suffix, after[from : len(after)-suffix]
}

func pagedNormalizedLen(value string) int64 {
	return int64(len(value) - strings.Count(value, "\r\n"))
}

func (d *editor) pagedAfterEdit(normalized int64) error {
	physical, err := d.paged.PhysicalOffset(context.Background(), normalized)
	if err != nil {
		return err
	}
	return d.placePagedSelection([2]int64{physical, physical})
}

func (d *editor) applyPagedEdits(edits []pagedtext.Edit) (bool, error) {
	if err := d.flushPagedEdit(); err != nil {
		return false, err
	}
	changed, err := d.paged.Apply(edits)
	if err != nil || !changed {
		return changed, err
	}
	return true, d.pagedAfterEdit(int64(edits[0].Span.Start) + pagedNormalizedLen(edits[0].Text))
}

func (d *editor) pagedUndo(redo bool) bool {
	if d.locked() || d.flushPagedEdit() != nil || !d.paged.Undo(redo) {
		return false
	}
	if err := d.syncPagedWindow(); err != nil {
		return false
	}
	d.pageView.reveal = true
	return true
}

func (d *editor) selectPagedLine(line, col int) error {
	if err := d.flushPagedEdit(); err != nil {
		return err
	}
	ctx := context.Background()
	segment, err := d.paged.ReadLineSegment(ctx, int64(max(0, line-1)), 0, viewportBytes)
	if errors.Is(err, pagedtext.ErrPageRange) {
		end := d.paged.Size()
		return d.placePagedSelection([2]int64{end, end})
	}
	if err != nil {
		return err
	}
	byteCol, runes := 0, max(col-1, 0)
	for runes > 0 {
		for byteCol < len(segment.Text) && runes > 0 {
			_, n := utf8.DecodeRuneInString(segment.Text[byteCol:])
			byteCol += n
			runes--
		}
		if segment.LineDone || runes == 0 {
			break
		}
		physical, err := segment.PhysicalOffset(byteCol)
		if err != nil {
			return err
		}
		start, err := d.paged.LineOffset(ctx, int64(max(0, line-1)))
		if err != nil {
			return err
		}
		segment, err = d.paged.ReadLineSegment(ctx, int64(max(0, line-1)), physical-start, viewportBytes)
		if err != nil {
			return err
		}
		byteCol = 0
	}
	at, err := segment.PhysicalOffset(byteCol)
	if err != nil {
		return err
	}
	return d.placePagedSelection([2]int64{at, at})
}

func (a *app) pagedEditorView(d *editor) {
	s := d.pagedView()
	c := ui.Current()
	width := ui.NewSignal(style.Fill)
	type pagedLook struct {
		font          codeFont
		pal           *palette
		textX         float32
		wrap, focused bool
	}
	look := ui.NewSignal(pagedLook{font: a.font, pal: a.pal})
	ranges := ui.NewSignalFunc([]ui.TextRange(nil), slices.Equal)
	horizontal := ui.ScrollView().Key("paged-horizontal").Ref(&d.scrollEl).TrackScroll(d.hscroll).
		Style(style.Direction(style.Horizontal), style.Overflow(style.ScrollX), style.Width(style.Fill),
			style.Height(style.Fill), style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }))
	size := horizontal.Size()
	horizontal.Children(func() {
		area := ui.TextAreaBufferBase(s.buf).ReadOnly(func() bool { a.uiChanges(); return a.chording() || d.locked() }).
			TextRanges(ranges)
		area.Key("editor-text").Ref(&d.area).Label(func() string { a.uiChanges(); return locales.EditorLabel(d.name()) }).
			Style(style.Width(width), style.Height(style.Fill), style.Dynamic(func() style.Attr {
				k := look.Get()
				col := k.pal.selectedDim
				if k.focused {
					col = k.pal.selected
				}
				return style.Of(editorFontStyle(k.font.font()), style.FixedLineHeight(k.font.lineH), style.TextColor(k.pal.text),
					style.TabSize(float32(k.font.tabSize)), style.Padding(editorPadY, textPadR, editorPadY, k.textX),
					style.SelectionColor(col), style.NoWrap(!k.wrap))
			})).TrackScroll(d.vscroll).
			ContextMenu(func(m *ui.Menu) { m.EditItems() }).
			OnHover(func(over bool) { d.pointerOver = over; a.invalidate() }).
			OnPointerMove(func(x, y float32) { d.pointer = ui.Point{X: x, Y: y}; a.rest.hushed = false; a.invalidate() }).
			OnPointer(func(ev ui.PointerEvent) {
				d.pointer = ui.Point{X: ev.X, Y: ev.Y}
				d.pressing = ev.Kind == ui.PointerPress || ev.Kind == ui.PointerMove
				if ev.Kind == ui.PointerPress {
					a.hushRest()
				}
				a.invalidate()
			}).OnScroll(func(ev ui.ScrollEvent) bool {
			a.hushRest()
			return a.swipeSideways(d.hscroll, ev) || a.pagedScroll(d, ev)
		})
		a.takeKeys(area.Element, placeEditor, func(ev ui.InputEvent) bool { return a.pagedKey(d, ev) })
		if d.focusNext {
			area.AutoFocus(ui.FocusOptions{PreventScroll: true})
		}
		wrapped := area.TrackLines()
		var behind, front func(*ui.Painter, ui.Rect)
		area.Draw(func(pt *ui.Painter, r ui.Rect) {
			if behind != nil {
				behind(pt, r)
			}
		}).
			DrawOver(func(pt *ui.Painter, r ui.Rect) {
				if front != nil {
					front(pt, r)
				}
			})
		type paneUpdate struct {
			change, edit uint64
			size         ui.Size
			lines        ui.TextLines
			x, y, maxX   float32
			focused      bool
			mods         ui.Modifiers
		}
		mounted := func() bool { return area.Valid() && d.paged != nil && d.pageView == s }
		apply := func(v paneUpdate) {
			if !mounted() || !a.editorIsShown(d) {
				return
			}
			if !area.Composing() {
				if err := d.flushPagedEdit(); err != nil {
					s.err = err
				}
			}
			if err := d.syncPagedWindow(); err != nil {
				s.err = err
			}
			if s.version == 0 {
				if s.err != nil {
					a.fail("%s", s.err.Error())
					s.err = nil
				}
				return
			}
			a.refreshPagedMarks(d)
			for _, command := range d.cmds {
				command(d)
				if !mounted() {
					return
				}
			}
			d.cmds = nil
			if d.pending != nil {
				for i, at := range d.pending {
					s.sel[i], _ = s.window.PhysicalOffset(byteAtRune(s.window.Text, at))
				}
				s.placed, s.reveal = false, !d.quiet
				d.pending, d.quiet = nil, false
			}
			if d.hidden {
				d.hidden = false
				d.vscroll.ScrollTo(0, d.hiddenY)
				s.placed = false
			}
			d.lines.native = v.lines
			if !s.placed {
				d.sel = d.pagedLocalSelection()
				d.caret = d.sel[1]
				area.SetTextSelection(d.sel[0], d.sel[1])
				if !s.reveal {
					d.vscroll.ScrollTo(0, d.vscroll.Y())
				}
				s.placed, s.reveal = true, false
			} else if anchor, caret := textAreaAnchorCaret(area, d.sel); d.sel != [2]int{anchor, caret} {
				d.sel, d.caret = [2]int{anchor, caret}, caret
				for i, at := range d.sel {
					s.sel[i], _ = s.window.PhysicalOffset(byteAtRune(s.window.Text, at))
				}
			}
			if d.focusNext {
				d.focusNext = false
				area.Focus(ui.FocusOptions{PreventScroll: true})
			}
			p, f := a.pal, a.editorFont(d)
			snap := s.buf.Snapshot()
			count := snap.LineCount()
			gutter := a.editorGutterWidth(max(s.line+count, d.pagedLineCount()))
			d.gutterW, d.textX = gutter, gutter+gutterGap
			view := d.scrollEl.Bounds()
			if view.H > 0 {
				d.lastView = view
			} else {
				view = d.lastView
			}
			g := geometry{lineH: f.lineH, n: count}
			wrap := a.wraps(d)
			if wrap {
				g.lines = &d.lines
				if d.hscroll.X() != 0 {
					d.hscroll.ScrollTo(0, 0)
				}
			}
			first, last := a.linesInView(g, d.vscroll.Y(), view.H)
			w := view.W
			if !wrap {
				for i := first; i <= last; i++ {
					w = max(w, d.textX+float32(s.lineColumns(snap, i))*f.charW+textPadR)
				}
			}
			if w > 0 {
				width.Set(style.Px(w))
			} else {
				width.Set(style.Fill)
			}
			look.Set(pagedLook{f, p, d.textX, wrap, v.focused})
			area.ScrollbarInsets(style.Pad(barInset, max(0, v.maxX-v.x)+barInset, barInset, 0))
			color := slices.Clone(a.pagedSyntax(d, snap, first, last))
			for _, match := range a.pagedFindMatches(d) {
				col := p.match
				if match.cur {
					col = p.matchNow
				}
				color = append(color, ui.TextRange{Start: match.from, End: match.to, Background: col})
			}
			ranges.Set(color)
			diags := diagnosticRuns(d.document, snap, first, last, d.diagnosticOrigin())
			if len(diags) > 0 {
				a.restHover(d, g, snap, false)
			}
			caretLine := snap.LineAt(min(d.caret, snap.Len()))
			behind = func(pt *ui.Painter, r ui.Rect) {
				y := r.Y + editorPadY + g.top(caretLine) - d.vscroll.Y()
				if d.sel[0] == d.sel[1] && y+f.lineH > r.Y && y < r.Y+r.H {
					pt.Fill(ui.Rect{X: r.X, Y: y, W: r.W, H: g.top(caretLine+1) - g.top(caretLine)}, p.line, 0)
				}
			}
			front = func(pt *ui.Painter, r ui.Rect) {
				x := r.X + d.hscroll.X()
				pt.Fill(ui.Rect{X: x, Y: r.Y, W: d.textX - 2, H: r.H}, p.editor, 0)
				font := editorFontStyle(f.font())
				nh := pt.ShapeText("0", font, 0).Height
				first, last := a.linesInView(g, d.vscroll.Y(), r.H)
				for line := first; line <= last; line++ {
					global := s.line + line
					label := strconv.Itoa(global + 1)
					col := p.gutter
					if line == caretLine && v.focused {
						col = p.gutterNow
					}
					y := r.Y + editorPadY + g.top(line) - d.vscroll.Y()
					if d.git.Version == s.version && global < len(d.git.Lines) {
						bar := ui.Rect{X: x + gutter - 7, Y: y, W: 3, H: f.lineH}
						switch d.git.Lines[global] {
						case linediff.Added:
							pt.Fill(bar, p.added, 0)
						case linediff.Modified:
							pt.Fill(bar, p.changed, 0)
						case linediff.Deleted, linediff.DeletedBelow:
							bar.W, bar.H = 7, 5
							pt.Fill(bar, p.removed, 2.5)
						}
					}
					pt.Text(pt.ShapeText(label, font, 0), x+gutter-14-foldColW-float32(len(label))*f.charW, y+(f.lineH-nh)/2, col)
				}
				rows := (*wrapRows)(nil)
				if wrap {
					rows = a.rowsOf(d, snap, first, last, r.W-d.textX-textPadR)
				}
				for _, dg := range diags {
					start, end := snap.LineRange(dg.line)
					x0 := f.width(snap.Slice(start, min(start+dg.start, end)))
					x1 := f.width(snap.Slice(start, min(start+dg.end, end)))
					rows.pieces(dg.line, x0, x1, func(row int, left, right float32) {
						y := r.Y + editorPadY + g.top(dg.line) - d.vscroll.Y() + float32(row+1)*f.lineH - 2
						paintSquiggle(pt, r.X+d.textX+left, r.X+d.textX+max(right, left+4), y, p.diagColor(dg.severity))
					})
				}
			}
			area.Repaint()
			if s.err != nil {
				a.fail("%s", s.err.Error())
				s.err = nil
			}
		}
		var current paneUpdate
		update := ui.OnFrame(func(frame ui.Frame) bool {
			a.noteFrame(frame.Now)
			apply(current)
			return false
		})
		d.requestFrame = update.Start
		ui.OnCleanup(func() {
			if d.area == area.Element {
				d.requestFrame = nil
			}
		})
		ui.Watch(func() paneUpdate {
			if !mounted() {
				return paneUpdate{}
			}
			return paneUpdate{a.uiChanges(), s.buf.Edits(), size.Get(), wrapped.Get(),
				d.hscroll.X(), d.vscroll.Y(), d.hscroll.MaxX(), area.Focused(), c.Modifiers()}
		}, func(next, _ paneUpdate) {
			current = next
			update.Start()
		})
	})
}

func textAreaAnchorCaret(area *ui.TextAreaElement, previous [2]int) (int, int) {
	lo, hi := area.TextSelection()
	if previous[0] == hi {
		return hi, lo
	}
	return lo, hi
}

func (a *app) pagedScroll(d *editor, ev ui.ScrollEvent) bool {
	s := d.pageView
	if s == nil || ev.DY == 0 || a.font.lineH <= 0 {
		return false
	}
	y := d.vscroll.Y() + ev.DY
	before := ev.DY < 0 && y < 0 && s.window.Start > d.paged.TextStart()
	after := ev.DY > 0 && y > d.vscroll.MaxY() && !s.window.EOF
	if !before && !after {
		return false
	}
	if err := a.scrollPaged(d, ev.DY); err != nil {
		a.fail("%s", err.Error())
	}
	a.invalidate()
	return true
}

func (a *app) pagedKey(d *editor, ev ui.InputEvent) bool {
	s := d.pageView
	switch ev.Kind {
	case ui.InputPointerDown:
		a.hushRest()
	case editorPointerMove:
		if ev.Button < 0 {
			a.rest.hushed = false
		}
	case ui.InputKeyDown:
		if ev.Key == ui.KeyO && a.wave2aEditorKey(d, ev) {
			return true
		}
		if a.hoverKey(d, ev) {
			return true
		}
		a.hushRest()
	}
	if ev.Kind == ui.InputCommand {
		switch ev.Text {
		case "cut":
			a.copyPagedSelection(d, true)
		case "copy":
			if min(s.sel[0], s.sel[1]) >= s.window.Start && max(s.sel[0], s.sel[1]) <= s.window.End {
				return false
			}
			a.copyPagedSelection(d, false)
		case "selectAll":
			d.selectAllPaged()
		case "undo", "redo":
			d.pagedUndo(ev.Text == "redo")
		default:
			return false
		}
		a.invalidate()
		return true
	}
	if ev.Kind != ui.InputKeyDown {
		return false
	}
	cmd := ui.Ctrl
	if macKeys() {
		cmd = ui.Super
	}
	if ev.Key == ui.KeyZ && (ev.Mods == cmd || ev.Mods == cmd|ui.Shift) || ev.Key == ui.KeyY && ev.Mods == ui.Ctrl && cmd == ui.Ctrl {
		d.pagedUndo(ev.Key == ui.KeyY || ev.Mods&ui.Shift != 0)
		a.invalidate()
		return true
	}
	if ev.Key == ui.KeyA && ev.Mods == cmd {
		d.selectAllPaged()
		a.invalidate()
		return true
	}
	if ev.Key == ui.KeyX && ev.Mods == cmd {
		a.copyPagedSelection(d, true)
		a.invalidate()
		return true
	}
	if ev.Mods&^(ui.Shift|cmd) != 0 || d.sel[0] != d.sel[1] && ev.Mods&ui.Shift == 0 {
		return false
	}
	start, end := d.paged.TextStart(), d.paged.Size()
	var at int64
	switch {
	case ev.Mods&cmd != 0 && (ev.Key == ui.KeyHome || ev.Key == ui.KeyUp):
		at = start
	case ev.Mods&cmd != 0 && (ev.Key == ui.KeyEnd || ev.Key == ui.KeyDown):
		at = end
	case ev.Mods&cmd != 0:
		return false
	case (ev.Key == ui.KeyLeft || ev.Key == ui.KeyUp) && d.sel[1] == 0 && s.window.Start > start:
		at = s.window.Start - 1
	case (ev.Key == ui.KeyRight || ev.Key == ui.KeyDown) && d.sel[1] == s.buf.Len() && !s.window.EOF:
		ctx := context.Background()
		page, err := d.paged.ReadWindow(ctx, s.window.End, utf8.UTFMax)
		if err != nil || len(page.Text) == 0 {
			return false
		}
		_, width := utf8.DecodeRuneInString(page.Text)
		at, _ = page.PhysicalOffset(width)
	case ev.Key == ui.KeyPageDown && !s.window.EOF && d.vscroll.Y()+a.font.lineH*2 >= d.vscroll.MaxY():
		at = s.window.End
	case ev.Key == ui.KeyPageUp && s.window.Start > start && d.vscroll.Y() < a.font.lineH:
		at = max(start, s.window.Start-viewportBytes/2)
	default:
		return false
	}
	anchor := at
	if ev.Mods&ui.Shift != 0 {
		anchor = s.sel[0]
	}
	if err := d.placePagedSelection([2]int64{anchor, at}); err != nil {
		a.fail("%s", err.Error())
	}
	a.invalidate()
	return true
}

func (a *app) scrollPaged(d *editor, dy float32) error {
	if err := d.flushPagedEdit(); err != nil {
		return err
	}
	s := d.pageView
	ctx := context.Background()
	var start int64
	var y float32
	if dy > 0 {
		line := int((d.vscroll.Y() + dy) / a.font.lineH)
		line = min(line, max(0, s.buf.Snapshot().LineCount()-1))
		at, _ := s.buf.Snapshot().LineRange(line)
		start, _ = s.window.PhysicalOffset(byteAtRune(s.window.Text, at))
		if start == s.window.Start {
			// Long lines are shown in bounded, horizontally navigable slices.
			start = s.window.End
		}
	} else {
		rows := max(1, int((d.lastView.H-dy)/a.font.lineH))
		first := max(0, s.line-rows)
		var err error
		start, err = d.paged.LineOffset(ctx, int64(first))
		if err != nil {
			return err
		}
		if s.column > 0 {
			start = max(start, s.window.Start-viewportBytes/2)
		} else {
			y = max(0, float32(s.line-first)*a.font.lineH+dy)
		}
	}
	if err := d.loadPagedWindow(start); err != nil {
		return err
	}
	d.vscroll.ScrollTo(d.vscroll.X(), y)
	return nil
}

func (d *editor) selectAllPaged() {
	if d.flushPagedEdit() == nil {
		s := d.pagedView()
		s.sel, s.placed = [2]int64{d.paged.TextStart(), d.paged.Size()}, false
	}
}

func (a *app) copyPagedSelection(d *editor, cut bool) {
	if err := d.flushPagedEdit(); err != nil {
		a.fail("%s", err.Error())
		return
	}
	s := d.pagedView()
	lo, hi := min(s.sel[0], s.sel[1]), max(s.sel[0], s.sel[1])
	if lo == hi && cut {
		snap := s.buf.Snapshot()
		line := snap.LineAt(min(d.caret, snap.Len()))
		from, to := snap.LineRange(line)
		lo, _ = s.window.PhysicalOffset(byteAtRune(s.window.Text, from))
		hi, _ = s.window.PhysicalOffset(byteAtRune(s.window.Text, min(to+1, snap.Len())))
	}
	const maxCopyBytes = 8 << 20
	if hi-lo > maxCopyBytes {
		a.fail("%s", locales.ErrTooLarge())
		return
	}
	if hi == lo {
		return
	}
	ctx := context.Background()
	r, _, err := d.paged.OpenReader(ctx)
	if err == nil {
		defer r.Close()
		_, err = r.Seek(lo-d.paged.TextStart(), io.SeekStart)
	}
	if err == nil {
		var data []byte
		data, err = io.ReadAll(io.LimitReader(r, hi-lo))
		if err == nil {
			value := strings.ReplaceAll(strings.ReplaceAll(string(data), "\r\n", "\n"), "\r", "\n")
			a.services.Clipboard().SetText(value)
		}
	}
	if err == nil && cut && !d.locked() {
		var start, end int64
		start, err = d.paged.NormalizedOffset(ctx, lo)
		if err == nil {
			end, err = d.paged.NormalizedOffset(ctx, hi)
		}
		if err == nil {
			_, err = d.applyPagedEdits([]pagedtext.Edit{{Span: text.Span{Start: int(start), End: int(end)}}})
		}
	}
	if err != nil {
		a.fail("%s", err.Error())
	}
}

func byteAtRune(str string, n int) int {
	if n <= 0 {
		return 0
	}
	for from := range str {
		if n == 0 {
			return from
		}
		n--
	}
	return len(str)
}

func (d *document) pagedLineCount() int {
	if version := d.paged.Version(); d.pagedCount != version && d.paged.Indexed() {
		if lines, err := d.paged.BuildIndex(context.Background()); err == nil {
			d.pagedCount, d.pagedLines = version, int(lines)
		}
	}
	return d.pagedLines
}

func (a *app) pagedSyntax(d *editor, snap ui.TextSnapshot, first, last int) []ui.TextRange {
	s := d.pageView
	language := text.DetectLanguage(d.path, nil)
	if language != text.Go && language != text.JSON {
		if s.lexer == nil {
			s.lexer = highlight.New(highlight.Lexer(d.path), a.invalidate)
		}
		if s.lexer.Lexer() == nil {
			return nil
		}
		s.lexer.Request(snap, first, last)
		return s.colors.ranges(s.lexer, a.pal, snap, first, last, a.font.bold())
	}
	if s.lexVersion == snap.Version() && s.lexPal == a.pal && s.lexFirst == first && s.lexLast == last {
		return s.lex
	}
	s.lexVersion, s.lexPal, s.lexFirst, s.lexLast = snap.Version(), a.pal, first, last
	s.lex = s.lex[:0]
	if s.lexLanguage != language {
		s.lexLanguage = language
		clear(s.lexRows)
	}
	if s.lexRows == nil {
		s.lexRows = make([]pagedSyntaxRow, 64)
	}
	var state syntax.LineState
	for line := range last + 1 {
		start, end := snap.LineRange(line)
		if end-start > highlight.MaxLineRunes {
			state = syntax.LineState{}
			continue
		}
		value := snap.Line(line)
		row := &s.lexRows[line%len(s.lexRows)]
		if row.text != value || row.before != state {
			row.text, row.before = value, state
			row.tokens, row.after = syntax.AppendLineTokens(row.tokens[:0], language, value, state)
		}
		state = row.after
		if line < first {
			continue
		}
		for _, token := range row.tokens {
			kind := pagedTokenKind(token.Kind)
			if kind == highlight.Plain {
				continue
			}
			from := start + utf8.RuneCountInString(value[:token.Span.Start])
			to := from + utf8.RuneCountInString(value[token.Span.Start:token.Span.End])
			s.lex = append(s.lex, ui.TextRange{Start: from, End: to, Color: a.pal.syntax[kind]})
		}
	}
	return s.lex
}

func pagedTokenKind(kind syntax.TokenKind) highlight.Kind {
	switch kind {
	case syntax.TokenKeyword:
		return highlight.Keyword
	case syntax.TokenBuiltinType:
		return highlight.Type
	case syntax.TokenNumber:
		return highlight.Number
	case syntax.TokenString, syntax.TokenRawString, syntax.TokenRune:
		return highlight.String
	case syntax.TokenComment:
		return highlight.Comment
	case syntax.TokenOperator:
		return highlight.Operator
	case syntax.TokenPunctuation:
		return highlight.Punctuation
	case syntax.TokenKey:
		return highlight.Attribute
	case syntax.TokenBool, syntax.TokenNull:
		return highlight.Constant
	default:
		return highlight.Plain
	}
}
