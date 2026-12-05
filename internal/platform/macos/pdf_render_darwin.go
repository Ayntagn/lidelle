package macos

import (
	"bytes"
	"context"
	"fmt"
	"image"
	"image/color"
	"math"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/ebitengine/purego/objc"
)

const (
	cropBox         = uintptr(1)
	maxPagePixels   = 8_388_608
	maxPageSide     = 8192
	bitmapBudget    = 32 << 20
	maxCachedPages  = 4
	rgbaBitmapFlags = 1 | 4<<12 // kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big
)

type graphicsAPI struct {
	colorSpace func() uintptr
	freeColor  func(uintptr)
	bitmap     func(unsafe.Pointer, uintptr, uintptr, uintptr, uintptr, uintptr, uint32) uintptr
	data       func(uintptr) unsafe.Pointer
	release    func(uintptr)
	fillColor  func(uintptr, float64, float64, float64, float64)
	fillRect   func(uintptr, PDFRect)
	scale      func(uintptr, float64, float64)
}

var loadGraphics = sync.OnceValues(func() (graphicsAPI, error) {
	var api graphicsAPI
	handle, err := purego.Dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", purego.RTLD_NOW|purego.RTLD_LOCAL)
	if err != nil {
		return api, err
	}
	purego.RegisterLibFunc(&api.colorSpace, handle, "CGColorSpaceCreateDeviceRGB")
	purego.RegisterLibFunc(&api.freeColor, handle, "CGColorSpaceRelease")
	purego.RegisterLibFunc(&api.bitmap, handle, "CGBitmapContextCreate")
	purego.RegisterLibFunc(&api.data, handle, "CGBitmapContextGetData")
	purego.RegisterLibFunc(&api.release, handle, "CGContextRelease")
	purego.RegisterLibFunc(&api.fillColor, handle, "CGContextSetRGBFillColor")
	purego.RegisterLibFunc(&api.fillRect, handle, "CGContextFillRect")
	purego.RegisterLibFunc(&api.scale, handle, "CGContextScaleCTM")
	return api, nil
})

var (
	boundsForBox = objc.RegisterName("boundsForBox:")
	pageRotation = objc.RegisterName("rotation")
	drawWithBox  = objc.RegisterName("drawWithBox:toContext:")
)

type bitmapKey struct{ page, width, height int }

type pdfBitmap struct {
	pixels *image.RGBA
	page   PDFPageGeometry
}

func (b pdfBitmap) geometry() PDFPageGeometry { return b.page }
func (b pdfBitmap) rgba() *image.RGBA         { return b.pixels }

func (b pdfBitmap) Bounds() image.Rectangle { return b.pixels.Bounds() }
func (b pdfBitmap) ColorModel() color.Model { return color.RGBAModel }
func (b pdfBitmap) At(x, y int) color.Color { return b.pixels.RGBAAt(x, y) }

type cachedBitmap struct {
	key    bitmapKey
	bitmap pdfBitmap
}

func pdfGeometry(page objc.ID, index int) (PDFPageGeometry, error) {
	g := PDFPageGeometry{
		Crop:     objc.Send[PDFRect](page, boundsForBox, cropBox),
		Rotation: objc.Send[int](page, pageRotation),
	}
	w, h := g.Size()
	if w <= 0 || h <= 0 || math.IsNaN(w+h) || math.IsInf(w+h, 0) {
		return PDFPageGeometry{}, fmt.Errorf("PDF page %d has invalid crop dimensions", index)
	}
	return g, nil
}

func (s *darwinPDFSession) PageGeometry(ctx context.Context, index int) (PDFPageGeometry, error) {
	return withPDF(ctx, s, func() (PDFPageGeometry, error) {
		page, err := s.page(index)
		if err != nil {
			return PDFPageGeometry{}, err
		}
		return pdfGeometry(page, index)
	})
}

func (s *darwinPDFSession) Render(ctx context.Context, pageIndex int, scale float64) (image.Image, error) {
	return withPDF(ctx, s, func() (image.Image, error) {
		if scale <= 0 || math.IsNaN(scale) || math.IsInf(scale, 0) {
			return nil, ErrScale
		}
		page, err := s.page(pageIndex)
		if err != nil {
			return nil, err
		}
		g, err := pdfGeometry(page, pageIndex)
		if err != nil {
			return nil, err
		}
		width, height := g.Size()
		scale = min(scale, math.Sqrt(maxPagePixels)/math.Sqrt(width)/math.Sqrt(height),
			maxPageSide/max(width, height))
		pixelWidth := max(1, int(math.Ceil(width*scale)))
		pixelHeight := max(1, int(math.Ceil(height*scale)))
		if pixelWidth >= pixelHeight {
			pixelWidth = min(pixelWidth, maxPagePixels/pixelHeight)
		} else {
			pixelHeight = min(pixelHeight, maxPagePixels/pixelWidth)
		}
		key := bitmapKey{pageIndex, pixelWidth, pixelHeight}
		if bitmap, ok := s.cachedBitmap(key); ok {
			return bitmap, nil
		}
		bitmap, err := renderPDFPage(page, key, width, height)
		if err != nil {
			return nil, err
		}
		bitmap.page = g
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		s.cacheBitmap(key, bitmap)
		return bitmap, nil
	})
}

func (s *darwinPDFSession) cachedBitmap(key bitmapKey) (pdfBitmap, bool) {
	s.cacheMu.Lock()
	defer s.cacheMu.Unlock()
	if element := s.bitmaps[key]; element != nil {
		s.lru.MoveToFront(element)
		return element.Value.(cachedBitmap).bitmap, true
	}
	return pdfBitmap{}, false
}

func (s *darwinPDFSession) cacheBitmap(key bitmapKey, bitmap pdfBitmap) {
	s.cacheMu.Lock()
	defer s.cacheMu.Unlock()
	select {
	case <-s.done:
		return
	default:
	}
	size := len(bitmap.pixels.Pix)
	for s.cacheBytes+size > bitmapBudget || s.lru.Len() >= maxCachedPages {
		oldest := s.lru.Back()
		cached := oldest.Value.(cachedBitmap)
		s.cacheBytes -= len(cached.bitmap.pixels.Pix)
		delete(s.bitmaps, cached.key)
		s.lru.Remove(oldest)
	}
	s.bitmaps[key] = s.lru.PushFront(cachedBitmap{key, bitmap})
	s.cacheBytes += size
}

func renderPDFPage(page objc.ID, key bitmapKey, width, height float64) (pdfBitmap, error) {
	api, err := loadGraphics()
	if err != nil {
		return pdfBitmap{}, fmt.Errorf("load CoreGraphics: %w", err)
	}
	rgb := api.colorSpace()
	if rgb == 0 {
		return pdfBitmap{}, fmt.Errorf("create PDF bitmap color space")
	}
	defer api.freeColor(rgb)
	stride := key.width * 4
	bitmap := api.bitmap(nil, uintptr(key.width), uintptr(key.height), 8, uintptr(stride), rgb, rgbaBitmapFlags)
	if bitmap == 0 {
		return pdfBitmap{}, fmt.Errorf("allocate PDF bitmap %dx%d", key.width, key.height)
	}
	defer api.release(bitmap)
	api.fillColor(bitmap, 1, 1, 1, 1)
	api.fillRect(bitmap, PDFRect{Width: float64(key.width), Height: float64(key.height)})
	api.scale(bitmap, float64(key.width)/width, float64(key.height)/height)
	page.Send(drawWithBox, cropBox, bitmap)
	data := api.data(bitmap)
	if data == nil {
		return pdfBitmap{}, fmt.Errorf("read PDF bitmap pixels")
	}
	pixels := bytes.Clone(unsafe.Slice((*byte)(data), stride*key.height))
	return pdfBitmap{pixels: &image.RGBA{Pix: pixels, Stride: stride, Rect: image.Rect(0, 0, key.width, key.height)}}, nil
}

func (s *darwinPDFSession) trimBitmaps(ctx context.Context) {
	_, _ = withPDF(ctx, s, func() (struct{}, error) {
		s.clearBitmaps()
		return struct{}{}, nil
	})
}

func (s *darwinPDFSession) clearBitmaps() {
	s.cacheMu.Lock()
	defer s.cacheMu.Unlock()
	s.lru.Init()
	clear(s.bitmaps)
	s.cacheBytes = 0
}
