package main

import (
	"math"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/platform/macos"
)

func TestPDFHighlightGeometry(t *testing.T) {
	shape := macos.PDFPageGeometry{Crop: macos.PDFRect{X: 10, Y: 20, Width: 200, Height: 120}}
	box := macos.PDFRect{X: 24, Y: 30, Width: 20, Height: 20}
	for _, test := range []struct {
		rotation int
		x, y     float32
	}{
		{0, 14, 90},
		{90, 10, 14},
		{180, 166, 10},
		{270, 90, 166},
	} {
		shape.Rotation = test.rotation
		w, h := shape.Size()
		paper := ui.Rect{X: 3, Y: 5, W: float32(w), H: float32(h)}
		got := pdfMarkRect(shape, box, paper)
		want := ui.Rect{X: paper.X + test.x, Y: paper.Y + test.y, W: 20, H: 20}
		if math.Abs(float64(got.X-want.X))+math.Abs(float64(got.Y-want.Y))+
			math.Abs(float64(got.W-want.W))+math.Abs(float64(got.H-want.H)) > 0.001 {
			t.Errorf("rotation %d: got %+v, want %+v", test.rotation, got, want)
		}
	}
}
