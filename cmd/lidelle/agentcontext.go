package main

import (
	"sort"
	"strconv"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"lidelle/internal/linediff"
	"lidelle/locales"
)

// editorGutterWidth reserves an action lane clear of numbers and Git marks.
func (a *app) editorGutterWidth(lines int) float32 {
	w := a.font.gutterWidth(lines) + foldColW
	if a.settings.EditorAgentContext {
		w += lineCommentSize + 2
	}
	return w
}

// agentContextView offers the review gutter action on the hovered line or
// selected lines, without taking the pointer while text is being selected.
func (a *app) agentContextView(d *editor) {
	size := d.scrollEl.Size()
	ui.Dynamic(func() {
		a.uiChanges()
		if d.vscroll == nil {
			return
		}
		d.vscroll.Y()
		size.Get()
		a.agentContextContent(d)
	})
}

func (a *app) agentContextContent(d *editor) {
	if d.vscroll == nil || !a.settings.EditorAgentContext || d.selecting || a.review.draft != nil && a.review.ed == d {
		return
	}
	snap := d.buf.Snapshot()
	g := a.geometry(d, snap.LineCount())
	view := d.scrollEl.Bounds()
	first, last := lineSpan(snap, d.sel)
	line := last
	if d.reviewHover >= 0 {
		line = d.reviewHover
	} else if d.sel[0] == d.sel[1] || a.activeEditor() != d || a.focus != paneEditor {
		return
	} else {
		top, bottom := a.linesInView(g, d.vscroll.Y(), max(0, view.H-a.font.lineH))
		if first > bottom || last < top {
			return
		}
		line = min(last, bottom)
		if editorPadY+g.top(line) < d.vscroll.Y() && line < last {
			line++
		}
	}
	y := editorPadY + g.top(line) - d.vscroll.Y()
	if y < 0 || y+a.font.lineH > view.H {
		return
	}
	ui.Box().Key("agent-context-gutter").Style(s.Position(s.Absolute), s.Top(0), s.Left(0)).Children(func() {
		a.reviewLineButton(2, y+(a.font.lineH-lineCommentSize)/2, locales.AgentContextComment(), func() {
			if !a.settings.EditorAgentContext {
				return
			}
			n := editorExcerpt(d)
			if n == nil || line < n.from || line >= n.to || d.sel[0] == d.sel[1] {
				at, _ := d.buf.Snapshot().LineRange(line)
				d.sel = [2]int{at, at}
				d.selectRange(at, at, false)
				d.quiet = true
			}
			for i, col := range a.cols {
				if t := col.tab(); t != nil && t.ed == d {
					a.col, a.focus = i, paneEditor
					break
				}
			}
			a.commentEditor(d)
		})
	})
}

// editorReview displays source around a draft with room for its card.
// It is a presentation of a snapshot, never extra text in the document.
// Saving or cancelling returns to the normal editor and its undo history.
type editorReview struct {
	note     *reviewNote
	version  uint64
	font     codeFont
	cols     int
	wrap     bool
	file     diffFile
	tops     []float32
	scroll   *ui.ScrollState
	field    ui.Element
	pane     ui.Element
	started  bool
	height   float32
	viewH    float32
	width    float32
	contentW float32
	draw     func(*ui.Painter, ui.Rect)
}

func (a *app) editorReviewActive(d *editor) bool {
	return a.settings.EditorAgentContext && a.review.draft != nil && a.review.ed == d
}

func (a *app) editorReviewView(d *editor) bool {
	if !a.editorReviewActive(d) {
		return false
	}
	n := a.review.draft
	v := &editorReview{note: n, scroll: ui.NewScrollState()}
	d.reviewSource = v
	v.scroll.ScrollTo(d.hscroll.X(), d.vscroll.Y())
	bounds := ui.NewSignal(editorReviewBounds{})
	ui.ScrollView().Key("editor-review-source").Ref(&v.pane).TrackScroll(v.scroll).KeepFocus().
		Style(s.Overflow(s.ScrollBoth), s.Width(s.Fill), s.Height(s.Fill),
			s.Background(func() s.Color { a.uiChanges(); return a.pal.editor })).Children(func() {
		source := ui.Box().Style(s.Width(func() float32 { return bounds.Get().width }), s.Height(func() float32 { return bounds.Get().height })).
			Draw(func(pt *ui.Painter, r ui.Rect) {
				if v.draw != nil {
					v.draw(pt, r)
				}
			}).
			OnClick(func() { v.field.Focus(ui.FocusOptions{PreventScroll: true}) })
		source.Children(func() {
			box := a.noteCardBox("review-box", 0, 0, 0, 0).
				Style(s.Dynamic(func() s.Attr {
					b := bounds.Get()
					return s.Of(s.Left(b.card.X), s.Top(b.card.Y), s.Width(b.card.W), s.Height(b.card.H))
				})).Label(locales.ReviewCommentLabel())
			box.Children(func() { a.noteCard(n, d, noteTextW(max(d.lastView.W-float32(d.gutterW)-10, 160))) })
		})
		type reviewUpdate struct {
			revision, edit uint64
			size           ui.Size
			x, y           float32
		}
		size := v.pane.Size()
		ui.Watch(func() reviewUpdate {
			return reviewUpdate{a.uiChanges(), d.buf.Edits(), size.Get(), v.scroll.X(), v.scroll.Y()}
		}, func(_, _ reviewUpdate) {
			if !v.pane.Valid() {
				return
			}
			bounds.Set(a.refreshEditorReview(d, v))
			source.Repaint()
		})
	})
	ui.OnCleanup(func() {
		if d.reviewSource == v {
			d.reviewSource = nil
			d.resync, d.focusNext = true, true
			a.invalidate()
		}
	})
	return true
}

type editorReviewBounds struct {
	width, height float32
	card          ui.Rect
}

func (a *app) refreshEditorReview(d *editor, v *editorReview) editorReviewBounds {
	n := v.note
	a.followNote(n)
	view := v.pane.Bounds()
	if view.W <= 0 {
		view = d.lastView
	}
	d.gutterW = a.editorGutterWidth(d.buf.Snapshot().LineCount())
	left := d.gutterW - 4
	w := min(max(float32(160), view.W-left-14), maxNoteBoxW)
	v.width = w
	h := a.noteHeight(n, true, a.review.text, noteTextW(w))
	gap := h + 2*noteInset
	snap := d.buf.Snapshot()
	wrap := a.wraps(d)
	cols := max(1, int((view.W-d.gutterW-gutterGap-textPadR)/a.font.charW))
	if v.tops == nil || v.version != snap.Version() || v.font != a.font || v.wrap != wrap || wrap && v.cols != cols {
		v.version, v.font, v.wrap, v.cols = snap.Version(), a.font, wrap, cols
		// Keep only visible source strings. Unwrapped line positions need no
		// text measurement, and resizing does not scan the document again.
		v.file.new = diffSide{ok: true, lines: make([]string, snap.LineCount()), hl: d.hl}
		v.tops = make([]float32, snap.LineCount()+1)
		v.contentW = 0
		if !wrap {
			v.contentW = d.gutterW + gutterGap + float32(d.widest)*a.font.charW + textPadR
		}
		for i := 0; i < snap.LineCount(); i++ {
			rows := 1
			if wrap {
				shown, _ := expandTabs(clipLine(snap.Line(i)))
				rows = len(diffBreaks(shown, cols, true)) - 1
			}
			v.tops[i+1] = v.tops[i] + float32(rows)*a.font.lineH
		}
	}
	count := len(v.file.new.lines)
	if wrap && v.scroll.X() != 0 {
		v.scroll.ScrollTo(0, v.scroll.Y())
	}
	after := min(max(n.to, 1), count)
	cardY := editorPadY + v.tops[after]
	if (!v.started || v.height != h || v.viewH != view.H) && view.H > 0 {
		v.height, v.viewH = h, view.H
		v.started = true
		if cardY+gap > v.scroll.Y()+view.H || cardY < v.scroll.Y() {
			v.scroll.ScrollTo(v.scroll.X(), max(0, cardY-min(3*a.font.lineH, max(0, view.H-gap))))
		}
	}
	top := func(i int) float32 {
		y := editorPadY + v.tops[i]
		if i >= after {
			y += gap
		}
		return y
	}
	first := max(0, sort.Search(count, func(i int) bool { return top(i)+v.tops[i+1]-v.tops[i] > v.scroll.Y() })-1)
	last := min(count-1, sort.Search(count, func(i int) bool { return top(i) > v.scroll.Y()+view.H })+1)
	for i := first; i <= last; i++ {
		v.file.new.lines[i] = snap.Line(i)
		if !wrap {
			shown, _ := expandTabs(clipLine(v.file.new.lines[i]))
			v.contentW = max(v.contentW, d.gutterW+gutterGap+a.font.width(shown)+textPadR)
		}
	}
	d.refreshGitMarks(snap, a.post)
	if d.hl != nil {
		d.hl.Request(snap, first, last)
	}
	v.draw = func(pt *ui.Painter, r ui.Rect) {
		for i := first; i <= last; i++ {
			y := r.Y + top(i)
			if i >= n.from && i < n.to {
				pt.Fill(ui.Rect{X: r.X, Y: y, W: r.W, H: v.tops[i+1] - v.tops[i]}, a.pal.selectedDim, 0)
			}
			a.paintDiffLine(pt, &v.file, true, i, -1, r.X+d.gutterW+gutterGap, y, s.Color{}, cols, wrap)
		}
		// Paint the gutter over horizontally scrolled code, as the editor does.
		x := r.X + v.scroll.X()
		pt.Fill(ui.Rect{X: x, Y: r.Y, W: d.gutterW + gutterGap - 2, H: r.H}, a.pal.editor, 0)
		for i := first; i <= last; i++ {
			y, lineH := r.Y+top(i), v.tops[i+1]-v.tops[i]
			span := a.font.span(strconv.Itoa(i+1), a.pal.gutter)
			nw, nh := measureEditorText(pt.Theme(), 0, span)
			pt.RichText(x+d.gutterW-14-foldColW-nw, y+(a.font.lineH-nh)/2, 0, span)
			if i >= n.from && i < n.to {
				pt.Fill(ui.Rect{X: x + 3, Y: y, W: noteStripe, H: lineH}, a.pal.accent, 0)
			}
			if i < len(d.git.Lines) {
				bar := ui.Rect{X: x + d.gutterW - 7, Y: y, W: 3, H: lineH}
				switch d.git.Lines[i] {
				case linediff.Added:
					pt.Fill(bar, a.pal.added, 0)
				case linediff.Modified:
					pt.Fill(bar, a.pal.changed, 0)
				case linediff.Deleted, linediff.DeletedBelow:
					if d.git.Lines[i] == linediff.DeletedBelow {
						bar.Y += lineH
					}
					bar.Y -= 2.5
					bar.W, bar.H = 7, 5
					pt.Fill(bar, a.pal.removed, 2.5)
				}
			}
		}
	}
	return editorReviewBounds{width: max(view.W, v.contentW), height: top(count) + editorPadY,
		card: ui.Rect{X: v.scroll.X() + left, Y: cardY + noteInset, W: w, H: h}}
}
