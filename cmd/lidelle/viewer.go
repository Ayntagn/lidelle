package main

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"image"
	"image/color"
	"io"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	mygostyle "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	_ "golang.org/x/image/bmp"
	xdraw "golang.org/x/image/draw"
	_ "golang.org/x/image/webp"

	"lidelle/internal/bg"
	"lidelle/internal/kernel/media"
	"lidelle/internal/remote"
	"lidelle/internal/settings"
	"lidelle/internal/vfs"
	"lidelle/locales"
)

// imageExts are the raster files the viewer shows.
var imageExts = map[string]bool{".png": true, ".jpg": true, ".jpeg": true, ".gif": true, ".webp": true, ".bmp": true}

// isImage reports whether a file is a picture the viewer shows, by its
// extension.
func isImage(path string) bool { return imageExts[strings.ToLower(filepath.Ext(path))] }

func isPDFPath(path string) bool { return strings.EqualFold(filepath.Ext(path), ".pdf") }

// isSVG reports whether a document is an SVG, which previews as a
// picture.
func isSVG(d *document) bool {
	return d.path != "" && strings.EqualFold(filepath.Ext(d.path), ".svg")
}

// maxBitmapSide is the longest side of a bitmap drawn: a larger picture
// is scaled down to it as it is decoded, as textures have a limit.
const maxBitmapSide = 8192

// maxSVGSide is the longest side an SVG is drawn at, in DIPs: MyGo draws
// an SVG whole, and not past 4096 pixels, which is this on a 2× display.
// A diagram is drawn in tiles, of which this holds for the largest.
const maxSVGSide = 2048

// zoomSteps are the scales zooming in and out goes through.
var zoomSteps = []float32{0.05, 0.1, 0.25, 1.0 / 3, 0.5, 2.0 / 3, 1, 1.5, 2, 3, 4, 6, 8, 12, 16, 24, 32}

// viewer shows a picture, fitted to its pane until zoomed, and moved by
// dragging it once it is larger: an image file in a tab of its own, or
// the preview of an SVG or Markdown document.
type viewer struct {
	path string // the image file; "" for a document preview
	src  ui.ImageSource
	// w and h are the picture's size in DIPs, a pixel each for an image,
	// and size the bytes of the file.
	w, h float32
	size int64
	err  string
	// loaded is set once the picture was read, or failed to be.
	loaded bool
	// zoom is the scale it shows at, 0 for fitted to the pane; panX and
	// panY move its middle from the pane's.
	zoom       float32
	panX, panY float32
	// pane is the box it shows in, and paneW and paneH its size as the
	// last frame laid it out.
	pane         ui.Element
	focusNext    bool
	paneW, paneH float32
	// grab is where the pointer pressed on it, while it drags it.
	grab     bool
	grabX    float32
	grabY    float32
	diskGone bool
	// loading counts the reads of the file, so that an older one coming
	// late is dropped.
	loading     int
	cancelLoad  context.CancelFunc
	rasterLimit int

	// doc is the document an SVG or Markdown preview shows, version the
	// version of its text parsed last, and wait the timer of a parse after
	// an edit.
	doc     *document
	version uint64
	wait    *time.Timer
	// markdown is a Markdown preview's parsed text and place, nil for
	// an image or an SVG.
	markdown *markdownPreview
	// diagram is a Mermaid preview's diagram, drawn in style, while
	// drawing draws it again.
	diagram *mermaidDiagram
	style   mermaidStyle
	drawing bool
	// plugin is the preview a plugin renders, of a file it declares.
	plugin *pluginPreview
	// jsonl is the Table view of a file of JSON Lines.
	jsonl *jsonlTable
	pdf   *pdfViewer
	hex   *hexViewer
	csv   *csvViewer
	// rawHex marks an explicit Open as Hex tab, which can coexist with
	// the ordinary text or media view of the same path.
	rawHex     bool
	svgWarning string
	svgViewBox *media.SVGViewBox
}

func newDiskViewer(path string, hex bool) *viewer {
	v := &viewer{path: path, rawHex: hex}
	switch {
	case hex:
		v.hex = &hexViewer{}
	case isPDFPath(path):
		v.pdf = newPDFViewer(path)
	}
	return v
}

// newPreviewViewer makes the preview of an SVG, Mermaid or Markdown document.
func newPreviewViewer(d *document) *viewer {
	v := &viewer{doc: d}
	if isJSONL(d) {
		v.jsonl = newJSONLTable()
	}
	if isCSV(d) {
		v.csv = &csvViewer{}
	}
	return v
}

func (v *viewer) name() string { return filepath.Base(v.path) }

// loadImage marks the picture stale. The visible pane chooses a decode size
// once its viewport is known, keeping the old picture until it is ready.
func (a *app) loadImage(v *viewer) {
	v.releaseMedia()
	v.cancelPendingLoad()
	v.loaded, v.rasterLimit = false, 0
}

func (v *viewer) cancelPendingLoad() {
	if v.cancelLoad != nil {
		v.cancelLoad()
		v.cancelLoad = nil
	}
}

func (a *app) wantRaster(v *viewer, width, height float32) {
	if v.cancelLoad != nil || width <= 0 || height <= 0 {
		return
	}
	target := rasterTarget{width: width, height: height, zoom: v.zoom}
	want := target.limit(int(v.w), int(v.h))
	if v.loaded && (v.src == nil || want <= v.rasterLimit) {
		return
	}
	v.loading++
	n, path := v.loading, v.path
	ctx, cancel := context.WithCancel(context.Background())
	v.cancelLoad = cancel
	bg.Go(func() {
		defer recoverCrash()
		if ctx.Err() != nil {
			return
		}
		bm, w, h, size, err := decodeImageFor(path, target)
		if ctx.Err() != nil {
			return
		}
		a.post(func() {
			if v.loading != n || ctx.Err() != nil {
				return
			}
			v.cancelPendingLoad()
			v.loaded = true
			if err != nil {
				v.err = err.Error()
				v.rasterLimit = want
				return
			}
			v.err, v.size = "", size
			if v.w > 0 && (v.w != float32(w) || v.h != float32(h)) {
				v.zoom, v.panX, v.panY = 0, 0, 0 // another picture: fit it
			}
			// Zoomed in, its pixels show as squares, to be looked at one
			// by one, as in an image editor; smaller, it is smooth. Not
			// a picture decoded smaller than it is, which would show its
			// squares at its own size.
			if bw, bh := bm.Size(); bw == w && bh == h {
				bm.Pixelated()
			}
			v.src, v.w, v.h = bm, float32(w), float32(h)
			v.rasterLimit = target.limit(w, h)
		})
	})
}

// decodeImage reads an image file into a bitmap, at most maxBitmapSide
// on a side, and returns its own size.
func decodeImage(path string) (bm *ui.Bitmap, w, h int, size int64, err error) {
	return decodeImageFor(path, rasterTarget{})
}

func decodeImageFor(path string, target rasterTarget) (bm *ui.Bitmap, w, h int, size int64, err error) {
	data, err := readImage(path)
	if err != nil {
		return nil, 0, 0, 0, err
	}
	bm, w, h, err = decodeImageDataFor(data, target)
	if err != nil {
		return nil, 0, 0, 0, err
	}
	return bm, w, h, int64(len(data)), nil
}

// decodeImageData decodes an image into a bitmap, at most maxBitmapSide
// on a side, and returns its own size.
func decodeImageData(data []byte) (bm *ui.Bitmap, w, h int, err error) {
	return decodeImageDataFor(data, rasterTarget{})
}

type rasterTarget struct{ width, height, zoom float32 }

func (t rasterTarget) limit(w, h int) int {
	side := max(w, h)
	if min(w, h) <= 0 || t.width <= 0 || t.height <= 0 {
		return min(max(side, 1), maxBitmapSide)
	}
	scale := 2 * min(float64(t.width)/float64(w), float64(t.height)/float64(h))
	if t.zoom > 0 {
		scale = max(scale, 2*float64(t.zoom))
	}
	return max(1, min(maxBitmapSide, int(float64(side)*min(scale, 1))))
}

func decodeImageDataFor(data []byte, target rasterTarget) (*ui.Bitmap, int, int, error) {
	config, format, err := image.DecodeConfig(bytes.NewReader(data))
	if errors.Is(err, image.ErrFormat) {
		return nil, 0, 0, errors.New(locales.ErrNotImage())
	}
	if err != nil {
		return nil, 0, 0, err
	}
	w, h := config.Width, config.Height
	if w <= 0 || h <= 0 {
		return nil, 0, 0, errors.New(locales.ErrImageEmpty())
	}
	side, limit := max(w, h), target.limit(w, h)
	jpeg := format == "jpeg"
	// JPEG orientation can exchange the dimensions before a fit. Ask the
	// native thumbnailer whenever either aspect could need a smaller bitmap.
	if jpeg && side > min(limit, target.limit(h, w)) || format == "png" && side > limit {
		if bm, w, h, err := decodeNativeRaster(data, w, h, target, jpeg); err == nil {
			return bm, w, h, nil
		}
	}
	// Use MyGo's full decoder for images that already fit, including its
	// EXIF orientation handling. Keep that JPEG behavior on hosts without
	// the native thumbnailer.
	if (format == "png" || jpeg || format == "gif") && side <= limit || jpeg && side <= maxBitmapSide {
		bm, err := ui.DecodeBitmap(data)
		if err != nil {
			return nil, 0, 0, err
		}
		w, h := bm.Size()
		return bm, w, h, nil
	}
	img, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return nil, 0, 0, err
	}
	if side > limit {
		s := float64(limit) / float64(side)
		dst := image.NewRGBA(image.Rect(0, 0, max(1, int(float64(w)*s)), max(1, int(float64(h)*s))))
		xdraw.ApproxBiLinear.Scale(dst, dst.Bounds(), img, img.Bounds(), xdraw.Src, nil)
		img = dst
	}
	return ui.NewBitmap(img), w, h, nil
}

// readImage reads an image file that a document names, so may be a FIFO
// or a device: it opens without blocking, takes only a regular file, as
// the file opened says, and reads at most maxOpenBytes of it.
func readImage(path string) ([]byte, error) {
	if remote.Is(path) {
		data, err := vfs.ReadFileLimit(path, maxOpenBytes)
		if errors.Is(err, remote.ErrTooLarge) {
			err = errors.New(locales.ErrImageTooLarge())
		}
		return data, err
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, errors.New(locales.ErrImageNotRegular())
	}
	if info.Size() > maxOpenBytes {
		return nil, errors.New(locales.ErrImageTooLarge())
	}
	data, err := io.ReadAll(io.LimitReader(f, maxOpenBytes+1))
	if err == nil && int64(len(data)) > maxOpenBytes {
		err = errors.New(locales.ErrImageTooLarge())
	}
	return data, err
}

// svgDelay is how long after an edit an SVG's preview parses its text.
const svgDelay = 250 * time.Millisecond

type svgPreview struct {
	source         *ui.SVG
	viewBox        *media.SVGViewBox
	err, warning   string
	clearOldSource bool
}

// followSVG inspects a pinned source revision away from the UI thread.
func (a *app) followSVG(v *viewer) {
	d := v.doc
	if v.loaded && d.editVersion() == v.version || v.wait != nil || v.cancelLoad != nil {
		return
	}
	parse := func() {
		v.wait = nil
		if !slices.Contains(a.docs, d) || d.unread() {
			return
		}
		version, snap, paged := d.editVersion(), d.buf.Snapshot(), d.paged
		v.cancelLoad = mediaTask(a, context.Background(), func(ctx context.Context) (svgPreview, error) {
			var data []byte
			if paged != nil {
				if paged.Size()-paged.TextStart() > media.MaxSVGBytes {
					return svgPreview{err: locales.SvgSizeLimit(), clearOldSource: true}, nil
				}
				var err error
				data, _, err = paged.Materialize(ctx, media.MaxSVGBytes)
				if err != nil {
					return svgPreview{}, err
				}
			} else {
				if snap.ByteLen() > media.MaxSVGBytes {
					return svgPreview{err: locales.SvgSizeLimit(), clearOldSource: true}, nil
				}
				var source bytes.Buffer
				source.Grow(snap.ByteLen())
				snap.WriteTo(&source)
				data = source.Bytes()
			}
			return inspectSVGPreview(ctx, data), nil
		}, nil, func(result svgPreview, err error) {
			v.cancelLoad = nil
			if d.paged != paged || d.editVersion() != version {
				return
			}
			v.version, v.loaded = version, true
			v.err, v.svgWarning, v.svgViewBox = result.err, result.warning, result.viewBox
			if err != nil {
				v.err = err.Error()
				v.src = nil
				return
			}
			if result.clearOldSource {
				v.src = nil
			}
			if s := result.source; s != nil {
				w, h := s.Size()
				if v.w > 0 && (v.w != w || v.h != h) {
					v.zoom, v.panX, v.panY = 0, 0, 0
				}
				v.src, v.w, v.h = s, w, h
			}
		})
	}
	if !v.loaded {
		parse() // at once, as it opens
		return
	}
	a.afterPreview(v, parse)
}

func inspectSVGPreview(ctx context.Context, data []byte) svgPreview {
	checked := media.InspectSVG(data)
	result := svgPreview{viewBox: checked.ViewBox}
	switch {
	case !checked.Safe:
		result.err, result.clearOldSource = svgInspectionMessage(checked)
	case checked.Mode == media.WebViewImage:
		result.err, result.clearOldSource = locales.SvgUnsupportedFeatures(), true
	case ctx.Err() == nil:
		if len(checked.Warnings) > 0 {
			result.warning = locales.SvgGeometryWarning()
		}
		s, err := ui.ParseSVG(data)
		if err != nil {
			result.err = err.Error()
		} else if w, h := s.Size(); w <= 0 || h <= 0 {
			result.err = locales.ErrSVGNoSize()
		} else {
			result.source = s
		}
	}
	return result
}

func svgInspectionMessage(inspection media.SVGInspection) (message string, clearOldSource bool) {
	for _, d := range inspection.Diagnostics {
		switch d.Code {
		case "svg.size":
			return locales.SvgSizeLimit(), true
		case "svg.external", "svg.instruction":
			return locales.SvgExternalReference(), true
		case "svg.script", "svg.event", "svg.javascript":
			return locales.SvgActiveContent(), true
		case "svg.directive":
			return locales.SvgXMLDirective(), true
		}
	}
	return locales.SvgInvalidXML(), false
}

// followMermaid draws the diagram of a Mermaid document's preview again
// once its text or the theme changed, a moment after the last edit and
// away from the UI thread, keeping the last diagram that drew.
func (a *app) followMermaid(v *viewer) {
	d := v.doc
	st := a.mermaidStyle()
	if v.loaded && d.buf.Version() == v.version && st == v.style || v.wait != nil || v.drawing {
		return
	}
	draw := func() {
		v.wait = nil
		if !slices.Contains(a.docs, d) {
			return
		}
		v.drawing = true
		v.loading++
		n, ver, source := v.loading, d.buf.Version(), d.buf.String()
		ctx, cancel := context.WithCancel(context.Background())
		v.cancelLoad = cancel
		bg.Go(func() {
			defer recoverCrash()
			if ctx.Err() != nil {
				return
			}
			dg := renderMermaid(source, st)
			if ctx.Err() != nil {
				return
			}
			a.post(func() {
				if v.loading != n {
					return
				}
				v.cancelPendingLoad()
				v.drawing = false
				v.version, v.style, v.loaded = ver, st, true
				if dg.err != "" {
					v.err = dg.err
					return
				}
				v.err = ""
				if v.w > 0 && (v.w != dg.w || v.h != dg.h) {
					v.zoom, v.panX, v.panY = 0, 0, 0
				}
				v.diagram, v.src, v.w, v.h = dg, dg.svg, dg.w, dg.h
			})
		})
	}
	if !v.loaded {
		draw() // at once, as it opens
		return
	}
	a.afterPreview(v, draw)
}

func (a *app) afterPreview(v *viewer, update func()) {
	var pending *time.Timer
	pending = time.AfterFunc(svgDelay, func() {
		a.post(func() {
			if v.wait == pending {
				update()
			}
		})
	})
	v.wait = pending
}

// stop stops what the viewer waits for, as it goes.
func (v *viewer) stop() {
	v.releaseMedia()
	if v.wait != nil {
		v.wait.Stop()
		v.wait = nil
	}
	v.loading++
	v.cancelPendingLoad()
	v.src, v.diagram = nil, nil
	v.plugin = nil
	if v.markdown != nil {
		v.markdown.generation.Add(1)
	}
	if v.jsonl != nil {
		v.jsonl.gen.Add(1)
		v.jsonl = nil
	}
}

func (v *viewer) suspendBitmap() {
	v.releaseMedia()
	if v.path == "" && v.plugin == nil && (v.doc == nil || !isSVG(v.doc) && !isMermaid(v.doc)) {
		return
	}
	if v.wait != nil {
		v.wait.Stop()
		v.wait = nil
	}
	if v.src != nil || v.cancelLoad != nil || v.drawing || v.plugin != nil && v.plugin.tree != nil {
		v.loading++
		v.cancelPendingLoad()
		v.src, v.diagram = nil, nil
		v.loaded, v.drawing, v.rasterLimit = false, false, 0
		if p := v.plugin; p != nil {
			p.tree = nil
			if p.view != nil {
				p.view.tree = nil
			}
		}
	}
}

func (v *viewer) releaseMedia() {
	switch {
	case v.pdf != nil:
		v.pdf.release()
	case v.hex != nil:
		v.hex.release()
	case v.csv != nil:
		v.csv.release()
	}
}

func (t *colTab) releaseMedia() {
	if t.view != nil {
		t.view.suspendBitmap()
	} else if t.ed != nil && t.ed.preview != nil {
		v := t.ed.preview
		if v.csv != nil || isSVG(v.doc) {
			v.suspendBitmap()
		}
	}
}

func (t *colTab) hasMediaViewer() bool {
	if v := t.view; v != nil {
		return v.pdf != nil || v.hex != nil
	}
	if t.ed != nil && t.ed.preview != nil {
		v := t.ed.preview
		return v.csv != nil || isSVG(v.doc)
	}
	return false
}

func (a *app) hidesMedia() bool {
	if a.panelMax && a.window.PanelOpen {
		return true
	}
	h, ok := a.host.(*desktop)
	return ok && h.f != nil && h.f.mediaHidden
}

// fitMargin is the room a fitted picture leaves around it, in a pane
// that has room for it.
const fitMargin = 24

// fitScale is the scale that fits the picture in a pane w×h, never above
// its own size, with fitMargin around it.
func (v *viewer) fitScale(w, h float32) float32 {
	if v.w <= 0 || v.h <= 0 || w <= 0 || h <= 0 {
		return 1
	}
	if w > 8*fitMargin && h > 8*fitMargin {
		w, h = w-2*fitMargin, h-2*fitMargin
	}
	return min(1, w/v.w, h/v.h)
}

// maxScale is the largest the picture zooms to.
func (v *viewer) maxScale() float32 {
	if v.diagram != nil {
		side := float32(0)
		for _, t := range v.diagram.tiles {
			side = max(side, t.w, t.h)
		}
		return max(maxSVGSide/max(side, 1), 1)
	}
	if _, ok := v.src.(*ui.SVG); ok {
		return max(maxSVGSide/max(v.w, v.h), 1)
	}
	return zoomSteps[len(zoomSteps)-1]
}

// scaleIn is the scale the picture shows at in a pane w×h.
func (v *viewer) scaleIn(w, h float32) float32 {
	if v.zoom == 0 {
		return v.fitScale(w, h)
	}
	return v.zoom
}

// place returns where the picture shows in a pane w×h, from its top
// left, keeping it from being dragged out of the pane.
func (v *viewer) place(w, h float32) ui.Rect {
	s := v.scaleIn(w, h)
	iw, ih := v.w*s, v.h*s
	v.panX = clamp(v.panX, -max(iw-w, 0)/2, max(iw-w, 0)/2)
	v.panY = clamp(v.panY, -max(ih-h, 0)/2, max(ih-h, 0)/2)
	return ui.Rect{X: (w-iw)/2 + v.panX, Y: (h-ih)/2 + v.panY, W: iw, H: ih}
}

// zoomAt zooms to scale s, keeping the point x, y of the pane w×h where it
// is on the picture.
func (v *viewer) zoomAt(s, x, y, w, h float32) {
	old := v.scaleIn(w, h)
	s = clamp(s, zoomSteps[0], v.maxScale())
	// The point, from the picture's middle.
	dx, dy := x-w/2-v.panX, y-h/2-v.panY
	v.panX = x - w/2 - dx*s/old
	v.panY = y - h/2 - dy*s/old
	v.zoom = s
}

// zoomBy zooms a step in, or out, around the middle of the pane, or back
// to fitted for 0.
func (v *viewer) zoomBy(step int) {
	w, h := v.paneW, v.paneH
	if step == 0 || v.src == nil {
		v.zoom, v.panX, v.panY = 0, 0, 0
		return
	}
	now := v.scaleIn(w, h)
	next := now
	if step > 0 {
		for _, s := range zoomSteps {
			if s > now*1.001 {
				next = s
				break
			}
		}
	} else {
		for i := len(zoomSteps) - 1; i >= 0; i-- {
			if zoomSteps[i] < now*0.999 {
				next = zoomSteps[i]
				break
			}
		}
	}
	v.zoomAt(next, w/2, h/2, w, h)
}

// focus requests the canvas or table even if its tab is still mounting.
func (v *viewer) focus() {
	if v.pane.Valid() {
		v.pane.Focus()
		return
	}
	v.focusNext = true
}

func (v *viewer) retainPane(el ui.Element) {
	el.Ref(&v.pane)
	if v.focusNext {
		v.focusNext = false
		el.AutoFocus()
	}
}

// viewerScroll zooms with Cmd or Ctrl held and pans otherwise. Momentum
// from a previous swipe keeps panning even if a modifier is pressed later.
func (v *viewer) viewerScroll(ev ui.ScrollEvent) bool {
	if v.src == nil {
		return false
	}
	w, h := v.paneW, v.paneH
	if ev.Mods&(ui.Cmd|ui.Ctrl) != 0 && !ev.Momentum {
		v.zoomAt(v.scaleIn(w, h)*float32(math.Exp(float64(-ev.DY)/200)), ev.X, ev.Y, w, h)
	} else {
		v.panX -= ev.DX
		v.panY -= ev.DY
	}
	return true
}

func (v *viewer) viewerPointer(ev ui.PointerEvent) bool {
	if v.src == nil || ev.Button != 0 {
		return false
	}
	switch ev.Kind {
	case ui.PointerPress:
		if ev.Clicks == 2 {
			if v.zoom == 0 && v.fitScale(v.paneW, v.paneH) < 1 {
				v.zoomAt(1, ev.X, ev.Y, v.paneW, v.paneH)
			} else {
				v.zoomBy(0)
			}
			return true
		}
		v.grab, v.grabX, v.grabY = true, ev.X, ev.Y
		return true
	case ui.PointerMove:
		if v.grab {
			v.panX += ev.X - v.grabX
			v.panY += ev.Y - v.grabY
			v.grabX, v.grabY = ev.X, ev.Y
			return true
		}
	case ui.PointerRelease, ui.PointerCancel:
		if v.grab {
			v.grab = false
			return true
		}
	}
	return false
}

// viewerView is the pane of a viewer: the picture on a checkerboard,
// which shows what is transparent, or what kept it from showing.
func (a *app) viewerView(v *viewer, name string) {
	switch {
	case v.pdf != nil:
		a.pdfView(v)
	case v.hex != nil:
		a.hexView(v)
	case v.csv != nil:
		a.csvView(v)
	case v.markdown != nil:
		a.markdownView(v, name)
	case v.jsonl != nil:
		a.jsonlView(v, name)
	case v.doc != nil && !isMermaid(v.doc) && !isSVG(v.doc):
		ui.Watch(a.uiChanges, func(_, _ uint64) {
			if a.hidesMedia() {
				v.suspendBitmap()
				return
			}
			a.followPluginPreview(v)
		})
		showPlugin := ui.NewMemo(func() bool {
			a.uiChanges()
			return v.plugin != nil && v.plugin.tree != nil || v.err != "" && v.src == nil
		})
		ui.Show(showPlugin, func() {
			type preview struct {
				tree *viewNode
				err  string
			}
			ui.DynamicOn(func() preview {
				a.uiChanges()
				if v.plugin != nil && v.plugin.tree != nil {
					return preview{tree: v.plugin.tree}
				}
				return preview{err: v.err}
			}, func(_ preview) { a.pluginPreviewView(v, name) })
		}, func() {
			a.viewerCanvas(v, name)
		})
	default:
		a.viewerCanvas(v, name)
	}
}

func (a *app) viewerCanvas(v *viewer, name string) {
	label := locales.ImageLabel(name)
	if v.doc != nil {
		label = locales.PreviewLabel(name)
	}
	pane := ui.Box().Key("viewer").Style(
		mygostyle.Width(mygostyle.Fill), mygostyle.Height(mygostyle.Fill), mygostyle.Overflow(mygostyle.Clip),
		mygostyle.Background(func() mygostyle.Color { a.uiChanges(); return a.pal.editor }),
		mygostyle.Cursor(func() mygostyle.CursorShape {
			a.uiChanges()
			if v.grab {
				return mygostyle.CursorGrabbing
			}
			if v.src != nil {
				scale := v.scaleIn(v.paneW, v.paneH)
				if v.w*scale > v.paneW+0.5 || v.h*scale > v.paneH+0.5 {
					return mygostyle.CursorGrab
				}
			}
			return mygostyle.CursorDefault
		}),
	).Focusable().FocusRing(false).Label(label)
	v.retainPane(pane)
	a.takeKeys(pane, placeViewer, nil)
	pane.OnPointer(func(ev ui.PointerEvent) {
		if ev.Kind == ui.PointerPress {
			pane.Focus()
		}
		if v.viewerPointer(ev) {
			a.changed()
		}
	})
	pane.OnScroll(func(ev ui.ScrollEvent) bool {
		if v.viewerScroll(ev) {
			a.changed()
			return true
		}
		return false
	})
	pane.OnPinch(func(ev ui.Pinch) {
		if v.src != nil {
			v.zoomAt(v.scaleIn(v.paneW, v.paneH)*ev.Scale, ev.X, ev.Y, v.paneW, v.paneH)
			a.changed()
		}
	})
	type layout struct {
		size     ui.Size
		revision uint64
	}
	size := pane.Size()
	ui.Watch(func() layout {
		return layout{size.Get(), a.uiChanges()}
	}, func(next, _ layout) {
		v.paneW, v.paneH = next.size.Width, next.size.Height
		if a.hidesMedia() {
			v.suspendBitmap()
			pane.Repaint()
			return
		}
		switch {
		case v.doc != nil && isMermaid(v.doc):
			a.followMermaid(v)
		case v.doc != nil && isSVG(v.doc):
			a.followSVG(v)
		case v.path != "":
			a.wantRaster(v, v.paneW, v.paneH)
		}
		pane.Repaint()
	})
	ui.OnCleanup(func() { v.grab = false })
	pane.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := a.pal
		if v.src == nil {
			return
		}
		at := v.place(r.W, r.H)
		at.X, at.Y = r.X+at.X, r.Y+at.Y
		shown := intersect(at, r)
		if shown.W <= 0 || shown.H <= 0 {
			return
		}
		if at.W < r.W && at.H < r.H {
			// A soft shadow lifts a picture that fits off the pane.
			pt.Shadow(at, 0, 0, 6, 24, 0, p.shadow)
		}
		pt.Clip(shown, 0, func() {
			if v.diagram != nil {
				// A diagram is drawn on the color its labels are for.
				pt.Fill(at, v.style.bg, 0)
				v.diagram.draw(pt, at)
				return
			}
			// The checks start at the picture's corner, as it moves.
			tile := checkers(p.dark)
			for y := at.Y + float32(int((shown.Y-at.Y)/checkTile))*checkTile; y < shown.Y+shown.H; y += checkTile {
				for x := at.X + float32(int((shown.X-at.X)/checkTile))*checkTile; x < shown.X+shown.W; x += checkTile {
					pt.Image(tile, ui.Rect{X: x, Y: y, W: checkTile, H: checkTile}, ui.FillBox)
				}
			}
			pt.Image(v.src, at, ui.FillBox)
		})
		if at.W < r.W && at.H < r.H {
			// A hairline sets the picture off from the pane, as the
			// checks would not where it is transparent at its edges.
			pt.Border(ui.Rect{X: at.X - 1, Y: at.Y - 1, W: at.W + 2, H: at.H + 2}, p.border, 1, 0)
		}
	})
	pane.Children(func() {
		ui.Show(func() bool {
			a.uiChanges()
			return v.loaded && v.src == nil
		}, func() {
			ui.Column().Style(mygostyle.Width(mygostyle.Fill), mygostyle.Height(mygostyle.Fill), mygostyle.Align(mygostyle.Center), mygostyle.Justify(mygostyle.Center), mygostyle.Padding(24)).Children(func() {
				ui.Icon(iconImage()).Style(mygostyle.FontSize(32), mygostyle.TextColor(func() mygostyle.Color { a.uiChanges(); return a.pal.faint }))
				ui.Text(func() string {
					a.uiChanges()
					if v.err != "" {
						return locales.CannotShowWhy(name, v.err)
					}
					return locales.CannotShow(name)
				}).Style(mygostyle.FontSize(13), mygostyle.TextColor(func() mygostyle.Color { a.uiChanges(); return a.pal.muted }), mygostyle.TextAlign(mygostyle.Center), mygostyle.Margin(12, 0, 0, 0), mygostyle.MaxWidth(420))
			})
		})
		ui.Show(func() bool {
			a.uiChanges()
			return v.src != nil && (v.err != "" || v.svgWarning != "")
		}, func() {
			// Keep the last good picture visible beneath an error.
			ui.Row().Style(mygostyle.Position(mygostyle.Absolute), mygostyle.Top(8), mygostyle.Left(8), mygostyle.Right(8), mygostyle.Justify(mygostyle.Center)).PassThrough(true).Children(func() {
				ui.Text(func() string { a.uiChanges(); return cmp.Or(v.err, v.svgWarning) }).Style(
					mygostyle.FontSize(12), mygostyle.SingleLine(true), mygostyle.Padding(4, 10), mygostyle.Radius(6), mygostyle.BorderWidth(1), mygostyle.MaxWidth(mygostyle.Percent(100)),
					mygostyle.Background(func() mygostyle.Color { a.uiChanges(); return a.pal.chrome }),
					mygostyle.BorderColor(func() mygostyle.Color { a.uiChanges(); return a.pal.border }),
					mygostyle.TextColor(func() mygostyle.Color {
						a.uiChanges()
						if v.err != "" {
							return a.pal.dangerFg
						}
						return a.pal.muted
					}),
				)
			})
		})
	})
}

// checkTile is the size of the checkerboard's tile, in DIPs.
const checkTile = 256

// checkers returns the checkerboard's tile, of checks 8 DIPs wide.
func checkers(dark bool) *ui.Bitmap {
	if dark {
		return darkChecks()
	}
	return lightChecks()
}

var (
	lightChecks = sync.OnceValue(func() *ui.Bitmap { return checkTileOf(0xff, 0xe8) })
	darkChecks  = sync.OnceValue(func() *ui.Bitmap { return checkTileOf(0x2e, 0x26) })
)

func checkTileOf(a, b uint8) *ui.Bitmap {
	const n, cell = checkTile, 8
	img := image.NewRGBA(image.Rect(0, 0, n, n))
	for y := range n {
		for x := range n {
			g := a
			if (x/cell+y/cell)%2 == 1 {
				g = b
			}
			img.SetRGBA(x, y, color.RGBA{g, g, g, 0xff})
		}
	}
	return ui.NewBitmap(img)
}

func intersect(a, b ui.Rect) ui.Rect {
	x0, y0 := max(a.X, b.X), max(a.Y, b.Y)
	x1, y1 := min(a.X+a.W, b.X+b.W), min(a.Y+a.H, b.Y+b.H)
	return ui.Rect{X: x0, Y: y0, W: max(x1-x0, 0), H: max(y1-y0, 0)}
}

// zoomPercent is the scale the viewer shows at, as the status bar says it.
func (v *viewer) zoomPercent() string {
	return fmt.Sprintf("%d%%", int(math.Round(float64(v.scaleIn(v.paneW, v.paneH)*100))))
}

// sizeText is a size in bytes as people read it.
func sizeText(n int64) string {
	switch {
	case n < 1000:
		return fmt.Sprintf("%d B", n)
	case n < 1000*1000:
		return fmt.Sprintf("%.1f KB", float64(n)/1000)
	default:
		return fmt.Sprintf("%.1f MB", float64(n)/1000/1000)
	}
}

// setPreview shows a document rendered in its editor's place, or its text again.
func (a *app) setPreview(d *editor, on bool) {
	if on == (d.preview != nil) || on && (d.paged != nil && !isCSV(d.document) && !isSVG(d.document) || !canPreview(d.document)) {
		return
	}
	if on {
		place := float32(0)
		if isMarkdown(d.document) {
			place = a.readingPlace(d)
		}
		d.preview = newPreviewViewer(d.document)
		if isMarkdown(d.document) {
			// It opens where the text is.
			m := &markdownPreview{}
			m.sync.want, m.sync.placing = place, true
			d.preview.markdown = m
		}
		if t := d.preview.jsonl; t != nil {
			// It opens at the row of the caret's line.
			t.line = d.buf.Snapshot().LineAt(d.sel[1])
		}
	} else {
		place := float32(-1)
		if m := d.preview.markdown; m != nil && m.lines > 0 {
			place = m.sync.top
		}
		row := -1
		if t := d.preview.jsonl; t != nil && t.ix != nil && t.row >= 0 && t.row < t.count() {
			// The text opens at the line of the row chosen.
			row = int(t.ix.lines[t.rowAt(t.row)])
		}
		a.stopViewer(d.preview)
		d.preview = nil
		if ts := d.restoreTab; ts != nil {
			ts.Preview = false
		}
		if d.sync == syncDeferred {
			a.loadFile(d.document)
		}
		if place >= 0 {
			// The text opens where the preview was.
			a.textFromReading(d, place)
		}
		if row >= 0 {
			d.whenRead(func(d *editor) { d.selectLine(row+1, 1) })
		}
	}
	if t := a.activeTab(); t != nil && t.ed == d && a.focus == paneEditor {
		a.focusTab(t)
	}
	a.rememberTabs()
}

// setMarkdownOpen has Markdown files, .mdx included, open as their source,
// as Live Preview or rendered.
func (a *app) setMarkdownOpen(mode string) {
	a.setPref("markdownMode", func(p *settings.Prefs) { p.MarkdownMode = mode })
}

func (v *viewer) previewEditor() *editor {
	for _, d := range v.doc.views {
		if d.preview == v {
			return d
		}
	}
	return nil
}

// togglePreview switches between a document's source and rendered view.
func (a *app) togglePreview() {
	if d := a.activeEditor(); d != nil && a.previewable(d.document) {
		a.setPreview(d, d.preview == nil)
		a.focusColumn()
	}
}

// previewToSide shows the preview of the document shown in the column
// beside it, to its right or else its left, or in a new one to its right,
// and the text keeps the keyboard.
func (a *app) previewToSide() {
	d := a.activeEditor()
	if d == nil || !a.previewable(d.document) {
		return
	}
	if d.preview != nil {
		// The preview is shown already: the text goes beside it.
		a.setPreview(d, false)
	}
	src := a.column()
	var side *editor
	switch col := a.sideColumn(src); {
	case col == nil:
		a.splitRight()
		side = a.activeEditor()
	case col.showing(d.document) >= 0:
		// The column shows the document already: that tab previews it.
		i := col.showing(d.document)
		a.activate(col, i, true)
		side = col.tabs[i].ed
	default:
		at := col.active + 1
		at = a.addTab(col, at, &colTab{ed: cloneEditor(d)})
		a.activate(col, at, true)
		side = col.tabs[at].ed
	}
	// The text takes the keyboard back before the preview is shown, which
	// would take it.
	if col, i := a.locate(src.tab()); col != nil {
		a.activate(col, i, true)
	}
	if side != nil && side != d && side.document == d.document {
		a.setPreview(side, true)
	}
}

// textEditor returns the editor shown, showing its text in place of the
// rendered preview, for commands that work on the text. Nil when the
// column shows no editor.
func (a *app) textEditor() *editor {
	d := a.activeEditor()
	if d != nil && d.preview != nil {
		a.setPreview(d, false)
		a.focusColumn()
	}
	return d
}

// viewerStatus is the status bar's part for a picture: its size, the
// file's, and the zoom, which a click fits.
func (a *app) viewerStatus(v *viewer, item func(key, label, tip string, icon *ui.SVG, fn func()), text func(string) ui.Element) {
	p := a.pal
	if v.diskGone {
		ui.Row().Style(mygostyle.Padding(0, 6), mygostyle.Gap(5), mygostyle.Align(mygostyle.Center)).Children(func() {
			ui.Icon(iconTrash()).Style(mygostyle.FontSize(12), mygostyle.TextColor(p.danger))
			text(locales.DeletedOnDisk()).Style(mygostyle.TextColor(p.dangerFg))
		})
	}
	if v.jsonl != nil {
		a.jsonlStatus(v, item)
		return
	}
	var mediaStatus string
	switch {
	case v.pdf != nil:
		mediaStatus = v.pdf.status()
	case v.hex != nil:
		mediaStatus = v.hex.status()
	case v.csv != nil:
		mediaStatus = v.csv.status()
	}
	if mediaStatus != "" {
		item("media", mediaStatus, "", nil, nil)
	}
	if box := v.svgViewBox; box != nil {
		item("viewbox", locales.SvgViewBox(fmt.Sprintf("%g × %g", box.Width, box.Height)), "", nil, nil)
	}
	if m := v.markdown; m != nil {
		if m.words > 0 {
			item("words", locales.PreviewWords(m.words)+" · "+locales.PreviewMinutes(m.minutes), "", nil, nil)
		}
		item("preview", locales.PreviewWord(), "", nil, nil)
		return
	}
	if v.src == nil {
		return
	}
	item("dims", fmt.Sprintf("%d × %d", int(math.Round(float64(v.w))), int(math.Round(float64(v.h)))), "", nil, nil)
	if v.size > 0 {
		item("size", sizeText(v.size), "", nil, nil)
	}
	item("zoom", v.zoomPercent(), a.withKey(locales.FitToView(), "image.zoomReset"), nil, func() { v.zoomBy(0); a.changed() })
}
