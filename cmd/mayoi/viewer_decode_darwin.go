//go:build darwin

package main

import (
	"bytes"
	"fmt"
	"image"
	"runtime"
	"sync"
	"unsafe"

	"github.com/ebitengine/purego"
	"github.com/egoist/mygo/ui"
)

type imageIO struct {
	data           func(uintptr, unsafe.Pointer, int) uintptr
	free           func(uintptr)
	source         func(uintptr, uintptr) uintptr
	colorSpace     func() uintptr
	colorSpaceFree func(uintptr)
	bitmap         func(unsafe.Pointer, uintptr, uintptr, uintptr, uintptr, uintptr, uint32) uintptr
	bitmapData     func(uintptr) unsafe.Pointer
	width, height  func(uintptr) uintptr
	draw           func(uintptr, imageRect, uintptr)
	contextFree    func(uintptr)

	thumbnail                                      func(uintptr, uintptr, uintptr) uintptr
	properties                                     func(uintptr, uintptr, uintptr) uintptr
	dictionary                                     func(uintptr, *uintptr, *uintptr, int, uintptr, uintptr) uintptr
	number                                         func(uintptr, int, *int64) uintptr
	getValue                                       func(uintptr, uintptr) uintptr
	readNumber                                     func(uintptr, int, *int64) bool
	always, maxPixels, yes, orientation, transform uintptr
}

type imageRect struct{ x, y, width, height float64 }

var loadImageIO = sync.OnceValues(func() (imageIO, error) {
	open := func(name string) (uintptr, error) {
		return purego.Dlopen("/System/Library/Frameworks/"+name+".framework/"+name, purego.RTLD_NOW|purego.RTLD_LOCAL)
	}
	cf, err := open("CoreFoundation")
	if err != nil {
		return imageIO{}, err
	}
	graphics, err := open("CoreGraphics")
	if err != nil {
		return imageIO{}, err
	}
	io, err := open("ImageIO")
	if err != nil {
		return imageIO{}, err
	}
	var api imageIO
	purego.RegisterLibFunc(&api.data, cf, "CFDataCreate")
	purego.RegisterLibFunc(&api.free, cf, "CFRelease")
	purego.RegisterLibFunc(&api.source, io, "CGImageSourceCreateWithData")
	purego.RegisterLibFunc(&api.colorSpace, graphics, "CGColorSpaceCreateDeviceRGB")
	purego.RegisterLibFunc(&api.colorSpaceFree, graphics, "CGColorSpaceRelease")
	purego.RegisterLibFunc(&api.bitmap, graphics, "CGBitmapContextCreate")
	purego.RegisterLibFunc(&api.bitmapData, graphics, "CGBitmapContextGetData")
	purego.RegisterLibFunc(&api.width, graphics, "CGImageGetWidth")
	purego.RegisterLibFunc(&api.height, graphics, "CGImageGetHeight")
	purego.RegisterLibFunc(&api.draw, graphics, "CGContextDrawImage")
	purego.RegisterLibFunc(&api.contextFree, graphics, "CGContextRelease")
	purego.RegisterLibFunc(&api.thumbnail, io, "CGImageSourceCreateThumbnailAtIndex")
	purego.RegisterLibFunc(&api.properties, io, "CGImageSourceCopyPropertiesAtIndex")
	purego.RegisterLibFunc(&api.dictionary, cf, "CFDictionaryCreate")
	purego.RegisterLibFunc(&api.number, cf, "CFNumberCreate")
	purego.RegisterLibFunc(&api.getValue, cf, "CFDictionaryGetValue")
	purego.RegisterLibFunc(&api.readNumber, cf, "CFNumberGetValue")
	for _, key := range []struct {
		lib  uintptr
		name string
		out  *uintptr
	}{
		{io, "kCGImageSourceCreateThumbnailFromImageAlways", &api.always},
		{io, "kCGImageSourceThumbnailMaxPixelSize", &api.maxPixels},
		{io, "kCGImagePropertyOrientation", &api.orientation},
		{io, "kCGImageSourceCreateThumbnailWithTransform", &api.transform},
		{cf, "kCFBooleanTrue", &api.yes},
	} {
		address, err := purego.Dlsym(key.lib, key.name)
		if err != nil {
			return imageIO{}, err
		}
		*key.out = **(**uintptr)(unsafe.Pointer(&address))
	}
	return api, nil
})

func decodeNativeRaster(raw []byte, w, h int, target rasterTarget, orient bool) (*ui.Bitmap, int, int, error) {
	api, err := loadImageIO()
	if err != nil {
		return nil, 0, 0, err
	}
	data := api.data(0, unsafe.Pointer(unsafe.SliceData(raw)), len(raw))
	runtime.KeepAlive(raw)
	if data == 0 {
		return nil, 0, 0, fmt.Errorf("could not allocate image data")
	}
	defer api.free(data)
	src := api.source(data, 0)
	if src == 0 {
		return nil, 0, 0, fmt.Errorf("unsupported or invalid image")
	}
	defer api.free(src)
	const signed64 = 4
	keys := [...]uintptr{api.always, api.maxPixels, api.transform}
	values := [...]uintptr{api.yes, 0, api.yes}
	keyCount := 2
	if orient {
		keyCount++
		if properties := api.properties(src, 0, 0); properties != 0 {
			var orientation int64
			if number := api.getValue(properties, api.orientation); number != 0 && api.readNumber(number, signed64, &orientation) && orientation >= 5 && orientation <= 8 {
				w, h = h, w
			}
			api.free(properties)
		}
	}
	maxSide := int64(target.limit(w, h))
	number := api.number(0, signed64, &maxSide)
	if number == 0 {
		return nil, 0, 0, fmt.Errorf("could not allocate thumbnail limit")
	}
	defer api.free(number)
	values[1] = number
	options := api.dictionary(0, &keys[0], &values[0], keyCount, 0, 0)
	if options == 0 {
		return nil, 0, 0, fmt.Errorf("could not allocate thumbnail options")
	}
	defer api.free(options)
	ref := api.thumbnail(src, 0, options)
	if ref == 0 {
		return nil, 0, 0, fmt.Errorf("could not decode image")
	}
	defer api.free(ref)
	bm, err := api.bitmapOf(ref)
	return bm, w, h, err
}

func (api imageIO) bitmapOf(ref uintptr) (*ui.Bitmap, error) {
	width, height := int(api.width(ref)), int(api.height(ref))
	if width < 1 || height < 1 || width > maxBitmapSide || height > maxBitmapSide {
		return nil, fmt.Errorf("invalid thumbnail dimensions")
	}
	space := api.colorSpace()
	if space == 0 {
		return nil, fmt.Errorf("could not create an image color space")
	}
	defer api.colorSpaceFree(space)
	stride := width * 4
	const rgbaBitmap = 1 | 4<<12 // premultiplied last, 32-bit big-endian byte order
	bitmap := api.bitmap(nil, uintptr(width), uintptr(height), 8, uintptr(stride), space, rgbaBitmap)
	if bitmap == 0 {
		return nil, fmt.Errorf("could not allocate an image bitmap")
	}
	defer api.contextFree(bitmap)
	api.draw(bitmap, imageRect{width: float64(width), height: float64(height)}, ref)
	pixels := api.bitmapData(bitmap)
	if pixels == nil {
		return nil, fmt.Errorf("could not read the image bitmap")
	}
	rgba := &image.RGBA{
		Pix:    bytes.Clone(unsafe.Slice((*byte)(pixels), stride*height)),
		Stride: stride,
		Rect:   image.Rect(0, 0, width, height),
	}
	return ui.NewBitmap(rgba), nil
}
