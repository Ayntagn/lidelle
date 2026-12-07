package main

import (
	"bytes"
	"fmt"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// appTester shares the pointer and clock conventions used by the app's
// geometry assertions while driving MyGo's retained test window.
type appTester struct {
	*ui.Tester
	ctx       *ui.Context
	clicked   ui.Point
	clickedAt time.Time
	clicks    int
}

type testDimension interface {
	~int | ~float32 | ~float64
}

func newUITester[W, H testDimension](view func(), w W, h H) *appTester {
	return newUITesterWith(view, w, h, ui.TesterOptions{Now: time.Now()})
}

func newUITesterWith[W, H testDimension](view func(), w W, h H, opts ui.TesterOptions) *appTester {
	t := new(appTester)
	t.Tester = ui.NewTesterWith(func() {
		t.ctx = ui.Current()
		view()
	}, float32(w), float32(h), opts)
	return t
}

func (t *appTester) Now() time.Time { return t.ctx.Now() }

func (t *appTester) FramePending() bool { return t.FrameRequested() || t.Timers() > 0 }

func (t *appTester) SetSize(w, h int) { t.Resize(float32(w), float32(h)) }

func (t *appTester) ClickAt(x, y float32) {
	p, now := (ui.Point{X: x, Y: y}), t.Now()
	// These clicks stand in for the native pointer, which supplies the count.
	if p != t.clicked || now.Sub(t.clickedAt) > 500*time.Millisecond {
		t.clicks = 0
	}
	t.clicked, t.clickedAt = p, now
	t.clicks++
	t.Tester.ClickCount(p, t.clicks)
}

func (t *appTester) ClickWith(mods ui.Modifiers, label string) error {
	r, ok := t.Find(label)
	if !ok {
		return fmt.Errorf("element %q is not visible", label)
	}
	p := r.Center()
	t.ClickAtWith(mods, p.X, p.Y)
	return nil
}

func (t *appTester) ClickAtWith(mods ui.Modifiers, x, y float32) {
	p := ui.Point{X: x, Y: y}
	t.Tester.Press(p, mods)
	t.Tester.Release(p)
}

func (t *appTester) Press(x, y float32) { t.Tester.Press(ui.Point{X: x, Y: y}, 0) }

func (t *appTester) Release(x, y float32) { t.Tester.Release(ui.Point{X: x, Y: y}) }

func (t *appTester) RightClickAt(x, y float32) { t.Tester.RightClickAt(ui.Point{X: x, Y: y}) }

func (t *appTester) Move(x, y float32) { t.MoveTo(ui.Point{X: x, Y: y}) }

func (t *appTester) Scroll(x, y, dx, dy float32) { t.Tester.Scroll(ui.Point{X: x, Y: y}, dx, dy) }

func (t *appTester) Wheel(x, y, dx, dy float32) {
	t.Tester.Wheel(ui.Point{X: x, Y: y}, dx, dy, false, 0)
}

func (t *appTester) Pinch(x, y, scale float32) { t.Tester.Pinch(ui.Point{X: x, Y: y}, scale) }

func (t *appTester) DragFiles(x, y float32) bool { return t.Tester.DragFiles(ui.Point{X: x, Y: y}) }

func (t *appTester) DropFiles(x, y float32, paths ...string) bool {
	return t.Tester.DropFiles(ui.Point{X: x, Y: y}, paths...)
}

func (t *appTester) TypeKey(mods ui.Modifiers, key ui.Key, text string) {
	t.KeyPress(mods, key)
	t.Type(text)
	t.KeyRelease(mods, key)
}

// spanHasStyle compares the span's rendering with the rendering produced
// by applying the expected attributes explicitly.
func spanHasStyle(span ui.Span, attrs ...style.Attr) bool {
	// A space can paint no ink even when its attributes differ.
	span.Text = "M"
	image := func(span ui.Span) []byte {
		return ui.Render(func() { ui.Spans([]ui.Span{span}) }, 260, 80, 2).Pix
	}
	before := image(span)
	span.Style = style.Of(span.Style, style.Of(attrs...))
	return bytes.Equal(before, image(span))
}
