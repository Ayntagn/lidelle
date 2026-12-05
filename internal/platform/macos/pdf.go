// Package macos provides zero-CGO adapters for system services.
package macos

import (
	"context"
	"errors"
	"image"
)

var (
	ErrUnsupported = errors.New("PDFKit is unavailable on this platform")
	ErrClosed      = errors.New("PDF session is closed")
	ErrLocked      = errors.New("PDF is locked")
	ErrPassword    = errors.New("incorrect PDF password")
	ErrPage        = errors.New("PDF page index is out of range")
	ErrScale       = errors.New("PDF render scale must be finite and positive")
)

type PDFInfo struct {
	PageCount int
	Encrypted bool
	Locked    bool
}

// PDFPoint and PDFRect use PDF page coordinates, with Y increasing upwards.
type PDFPoint struct{ X, Y float64 }
type PDFRect struct{ X, Y, Width, Height float64 }

type PDFPageGeometry struct {
	Crop     PDFRect
	Rotation int
}

// Size returns the displayed page dimensions in points, after rotation.
func (g PDFPageGeometry) Size() (width, height float64) {
	if g.Rotation%180 != 0 {
		return g.Crop.Height, g.Crop.Width
	}
	return g.Crop.Width, g.Crop.Height
}

type PDFPageSelection struct {
	Page  int
	Rects []PDFRect
}

type PDFSelection struct {
	Text  string
	Pages []PDFPageSelection
}

type PDFHit = PDFSelection

// PDFGeometry reports the page crop box and clockwise rotation in degrees
// for a bitmap returned by PDFSession.Render. Use these to translate page
// coordinates to the displayed bitmap, independent of its render scale.
func PDFGeometry(bitmap image.Image) (crop PDFRect, rotation int, ok bool) {
	if page, present := bitmap.(interface{ geometry() PDFPageGeometry }); present {
		g := page.geometry()
		return g.Crop, g.Rotation, true
	}
	return PDFRect{}, 0, false
}

// PDFPixels returns the raster's premultiplied pixels for a renderer that
// can use them directly. The session shares this immutable image with its cache.
func PDFPixels(bitmap image.Image) image.Image {
	if page, ok := bitmap.(interface{ rgba() *image.RGBA }); ok {
		return page.rgba()
	}
	return bitmap
}

// PDFSession uses zero-based page indices. Close is safe to call repeatedly.
type PDFSession interface {
	Info(ctx context.Context) (PDFInfo, error)
	PageGeometry(ctx context.Context, page int) (PDFPageGeometry, error)
	Render(ctx context.Context, page int, scale float64) (image.Image, error)
	Find(ctx context.Context, query string) ([]PDFHit, error)
	Select(ctx context.Context, page int, from, to PDFPoint) (PDFSelection, error)
	Unlock(ctx context.Context, password string) error
	Close() error
}

// TrimPDFBitmaps releases cached rendered pages while leaving the PDF open.
func TrimPDFBitmaps(ctx context.Context, session PDFSession) {
	if cache, ok := session.(interface{ trimBitmaps(context.Context) }); ok {
		cache.trimBitmaps(ctx)
	}
}
