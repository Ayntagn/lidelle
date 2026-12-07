package main

import (
	"context"
	"errors"
	"fmt"
	"image"
	"math"
	"net/url"
	"path/filepath"
	"strconv"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/platform/macos"
	"lidelle/internal/remote"
	"lidelle/locales"
)

const (
	pdfPaperPad = 16
	pdfMaxZoom  = 4
)

var errRemotePDF = errors.New("PDFKit requires a local file")

// The page, zoom and pan survive suspension. The context owns the native
// session and every job started during one period of visibility.
type pdfViewer struct {
	path       string
	page       int
	zoom       float64 // zero fits the page
	panX, panY float32

	ctx     context.Context
	cancel  context.CancelFunc
	lease   chan struct{} // one native session even across a quick hide/show
	session macos.PDFSession
	info    macos.PDFInfo
	openErr error

	viewW, viewH float32
	dragX, dragY float32
	dragging     bool
	frame        pdfFrame
	request      pdfRaster
	renderErr    bool
	render       context.CancelFunc
	prefetch     context.CancelFunc

	query     string
	findInput *ui.TextInputElement
	wantFind  bool
	search    context.CancelFunc
	searching bool
	searchErr bool
	results   pdfMatches
	hit       int
	revealHit bool

	password  string
	unlocking bool
	unlockErr error
}

type pdfRaster struct {
	page          int
	width, height int
	zoom          float64
}

type pdfFrame struct {
	page    int
	shape   macos.PDFPageGeometry
	picture *ui.Bitmap
}

type pdfMatchMark struct {
	hit int
	box macos.PDFRect
}

type pdfMatches struct {
	pages []int
	marks map[int][]pdfMatchMark
}

func newPDFViewer(path string) *pdfViewer {
	return &pdfViewer{path: path, lease: make(chan struct{}, 1), hit: -1}
}

func (p *pdfViewer) release() {
	if p.cancel == nil {
		return
	}
	if p.render != nil {
		p.render()
	}
	if p.search != nil {
		p.search()
	}
	p.cancel()
	*p = pdfViewer{path: p.path, page: p.page, zoom: p.zoom, panX: p.panX, panY: p.panY, lease: p.lease, hit: -1}
}

// pdfTask posts a result to the view while its visibility and request are
// still current. PDFKit serializes calls on each native session.
func pdfTask[T any](a *app, owner context.Context, run func(context.Context) (T, error), done func(T, error)) context.CancelFunc {
	ctx, cancel := context.WithCancel(owner)
	var mu sync.Mutex
	var result, zero T
	var resultErr error
	clearResult := func() {
		mu.Lock()
		result, resultErr = zero, nil
		mu.Unlock()
	}
	bg.Go(func() {
		defer recoverCrash()
		if ctx.Err() != nil {
			return
		}
		data, err := run(ctx)
		mu.Lock()
		if ctx.Err() != nil {
			mu.Unlock()
			return
		}
		result, resultErr = data, err
		mu.Unlock()
		a.post(func() {
			mu.Lock()
			value, err := result, resultErr
			result, resultErr = zero, nil
			mu.Unlock()
			if ctx.Err() == nil {
				done(value, err)
			}
			cancel()
		})
	})
	return func() {
		cancel()
		// The post can remain queued while its project is offscreen.
		clearResult()
	}
}

func (p *pdfViewer) open(a *app) {
	if p.cancel != nil {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	p.ctx, p.cancel = ctx, cancel
	path, lease := p.path, p.lease
	if remote.Is(path) {
		p.openErr = errRemotePDF
		return
	}
	type opened struct {
		session macos.PDFSession
		info    macos.PDFInfo
	}
	pdfTask(a, ctx, func(work context.Context) (opened, error) {
		select {
		case lease <- struct{}{}:
		case <-work.Done():
			return opened{}, work.Err()
		}
		handedOff := false
		defer func() {
			if !handedOff {
				<-lease
			}
		}()
		if err := work.Err(); err != nil {
			return opened{}, err
		}
		session, err := macos.OpenPDF(path)
		if err != nil {
			return opened{}, err
		}
		info, err := session.Info(work)
		if err != nil {
			_ = session.Close()
			return opened{}, err
		}
		// Close releases the bitmap cache before waiting for any native
		// call that PDFKit has already entered.
		context.AfterFunc(ctx, func() {
			defer func() { <-lease }()
			_ = session.Close()
		})
		handedOff = true
		return opened{session, info}, nil
	}, func(o opened, err error) {
		p.session, p.info, p.openErr = o.session, o.info, err
		if !o.info.Locked {
			p.goPage(p.page)
		}
	})
}

func (p *pdfViewer) ready() bool { return p.info.PageCount > 0 && !p.info.Locked }

func (p *pdfViewer) focusFind() {
	if !p.ready() {
		return
	}
	if p.findInput == nil || !p.findInput.Valid() {
		p.wantFind = true
		return
	}
	p.findInput.Focus()
	p.findInput.SetTextSelection(0, utf8.RuneCountInString(p.query))
}

func (p *pdfViewer) unlock(a *app) {
	if p.unlocking || !p.info.Locked || p.session == nil {
		return
	}
	session, password := p.session, p.password
	p.password, p.unlocking, p.unlockErr = "", true, nil
	pdfTask(a, p.ctx, func(ctx context.Context) (macos.PDFInfo, error) {
		if err := session.Unlock(ctx, password); err != nil {
			return macos.PDFInfo{}, err
		}
		return session.Info(ctx)
	}, func(info macos.PDFInfo, err error) {
		p.unlocking, p.unlockErr = false, err
		if err == nil {
			p.info = info
			p.goPage(p.page)
		}
	})
}

func (p *pdfViewer) goPage(page int) {
	if next := min(max(page, 0), max(0, p.info.PageCount-1)); p.page != next {
		p.page, p.panX, p.panY, p.dragging = next, 0, 0, false
		p.revealHit = false
	}
}

func (p *pdfViewer) zoomBy(by int) {
	if by == 0 {
		p.zoom, p.panX, p.panY = 0, 0, 0
		return
	}
	if p.frame.picture == nil || p.frame.page != p.page {
		return
	}
	scale := p.drawScale(float64(p.viewW), float64(p.viewH))
	next := scale
	if by > 0 {
		for _, step := range zoomSteps {
			if s := float64(step); s > scale*1.001 && s <= pdfMaxZoom {
				next = s
				break
			}
		}
	} else {
		for i := len(zoomSteps) - 1; i >= 0; i-- {
			if s := float64(zoomSteps[i]); s < scale*0.999 {
				next = s
				break
			}
		}
	}
	if next != scale {
		p.zoomAt(next, p.viewW/2, p.viewH/2)
	}
}

func pdfFitScale(shape macos.PDFPageGeometry, width, height float64) float64 {
	w, h := shape.Size()
	return min(max(1, width-2*pdfPaperPad)/w, max(1, height-2*pdfPaperPad)/h, pdfMaxZoom)
}

func (p *pdfViewer) drawScale(width, height float64) float64 {
	if p.zoom > 0 {
		return p.zoom
	}
	return pdfFitScale(p.frame.shape, width, height)
}

func (p *pdfViewer) status() string {
	if !p.ready() {
		return ""
	}
	zoom := p.zoom
	if zoom == 0 && p.frame.picture != nil && p.frame.page == p.page {
		zoom = p.drawScale(float64(p.viewW), float64(p.viewH))
	}
	zoomLabel := locales.PdfFit()
	if zoom > 0 {
		zoomLabel = fmt.Sprintf("%d%%", max(1, int(math.Round(zoom*100))))
	}
	return locales.PdfPageStatus(strconv.Itoa(p.page+1), strconv.Itoa(p.info.PageCount), zoomLabel)
}

func (r pdfRaster) scale(shape macos.PDFPageGeometry) float64 {
	if r.zoom > 0 {
		return 2 * r.zoom
	}
	return 2 * pdfFitScale(shape, float64(r.width), float64(r.height))
}

func (p *pdfViewer) wantRaster(a *app) {
	if !p.ready() || p.viewW < 1 || p.viewH < 1 {
		return
	}
	request := pdfRaster{page: p.page, zoom: p.zoom}
	if p.zoom == 0 {
		// Resizing a split by a point need not rasterize a new image.
		request.width = int(math.Ceil(float64(p.viewW)/32)) * 32
		request.height = int(math.Ceil(float64(p.viewH)/32)) * 32
	}
	if request == p.request {
		return
	}
	if p.render != nil {
		p.render()
	}
	if p.prefetch != nil {
		p.prefetch()
		p.prefetch = nil
	}
	p.request, p.renderErr = request, false
	type rasterized struct {
		shape  macos.PDFPageGeometry
		pixels image.Image
	}
	session := p.session
	p.render = pdfTask(a, p.ctx, func(ctx context.Context) (rasterized, error) {
		shape, err := session.PageGeometry(ctx, request.page)
		if err != nil {
			return rasterized{}, err
		}
		raster, err := session.Render(ctx, request.page, request.scale(shape))
		if err != nil {
			return rasterized{}, err
		}
		return rasterized{shape, macos.PDFPixels(raster)}, nil
	}, func(frame rasterized, err error) {
		p.render, p.renderErr = nil, err != nil
		if err == nil {
			p.frame.page, p.frame.shape = request.page, frame.shape
			if p.frame.picture == nil {
				p.frame.picture = ui.NewBitmap(frame.pixels)
			} else {
				p.frame.picture.Update(frame.pixels)
			}
			p.prefetchNext(request)
		}
	})
}

func (p *pdfViewer) prefetchNext(request pdfRaster) {
	page := p.page + 1
	if page >= p.info.PageCount {
		page = p.page - 1
	}
	if page < 0 {
		return
	}
	ctx, cancel := context.WithCancel(p.ctx)
	p.prefetch = cancel
	session := p.session
	bg.Go(func() {
		defer recoverCrash()
		defer cancel()
		shape, err := session.PageGeometry(ctx, page)
		if err != nil {
			return
		}
		w, h := shape.Size()
		scale := request.scale(shape)
		// Spend at most 4 MiB on speculative pixels.
		if math.Ceil(w*scale)*math.Ceil(h*scale) <= 1<<20 {
			_, _ = session.Render(ctx, page, scale)
		}
	})
}

func (p *pdfViewer) find(a *app) {
	if p.search != nil {
		p.search()
		p.search = nil
	}
	p.searching, p.searchErr, p.revealHit, p.hit, p.results = false, false, false, -1, pdfMatches{}
	if p.query == "" || !p.ready() {
		return
	}
	p.searching = true
	session, query := p.session, p.query
	p.search = pdfTask(a, p.ctx, func(ctx context.Context) (pdfMatches, error) {
		wait := time.NewTimer(140 * time.Millisecond)
		defer wait.Stop()
		select {
		case <-ctx.Done():
			return pdfMatches{}, ctx.Err()
		case <-wait.C:
		}
		hits, err := session.Find(ctx, query)
		if err != nil {
			return pdfMatches{}, err
		}
		results := pdfMatches{marks: make(map[int][]pdfMatchMark)}
		for _, hit := range hits {
			if err := ctx.Err(); err != nil {
				return pdfMatches{}, err
			}
			if len(hit.Pages) == 0 {
				continue
			}
			i := len(results.pages)
			results.pages = append(results.pages, hit.Pages[0].Page)
			for _, part := range hit.Pages {
				for _, box := range part.Rects {
					results.marks[part.Page] = append(results.marks[part.Page], pdfMatchMark{i, box})
				}
			}
		}
		return results, nil
	}, func(results pdfMatches, err error) {
		p.search, p.searching, p.searchErr = nil, false, err != nil
		p.results = results
		if len(results.pages) > 0 {
			p.hit = -1
			for i, page := range results.pages {
				if page >= p.page {
					p.hit = i - 1
					break
				}
			}
			p.stepMatch(1)
		}
	})
}

func (p *pdfViewer) stepMatch(by int) {
	n := len(p.results.pages)
	if n == 0 {
		return
	}
	p.hit = (p.hit + by + n) % n
	p.goPage(p.results.pages[p.hit])
	p.revealHit = true
}

func (a *app) pdfView(v *viewer) {
	p := v.pdf
	wide := ui.NewSignal(false)
	ui.Column().Key("pdf-viewer").Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }),
	).Children(func() {
		ui.Show(func() bool { a.uiChanges(); return p.ready() }, func() {
			a.pdfToolbar(v, wide)
			ui.Divider()
		})
		a.pdfCanvas(v, wide)
	})
}

func (a *app) pdfToolbar(v *viewer, wide *ui.Signal[bool]) {
	p := v.pdf
	ui.Box().Key("pdf-toolbar").Style(
		style.Width(style.Fill), style.Overflow(style.Clip), style.Padding(0, 6),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.chrome }),
		style.Columns(func() style.TrackList {
			if wide.Get() {
				return style.Tracks(style.FitContent(), style.Fr(1))
			}
			return style.Tracks(style.Fr(1))
		}),
		style.Rows(func() style.TrackList {
			if wide.Get() {
				return style.Tracks(style.Fixed(32))
			}
			return style.Tracks(style.Fixed(32), style.Fixed(30))
		}),
	).Role(ui.RoleToolbar).Label(locales.PdfLabel(v.name())).Children(func() {
		ui.Row().Key("pdf-nav").Style(style.Height(32), style.Gap(3), style.Align(style.Center), style.ColumnStart(1), style.RowStart(1)).Children(func() {
			a.pdfPageControls(p)
		})
		// Move the same field between the two rows so typing, selection and
		// focus survive changes to the pane width.
		ui.Row().Key("pdf-find-row").Style(style.Align(style.Center), style.MinWidth(0),
			style.ColumnStart(func() int {
				if wide.Get() {
					return 2
				}
				return 1
			}),
			style.RowStart(func() int {
				if wide.Get() {
					return 1
				}
				return 2
			}),
			style.Dynamic(func() style.Attr {
				if wide.Get() {
					return style.Padding(0, 0, 0, 3)
				}
				return style.Padding(0, 0, 2, 0)
			}),
		).Children(func() { a.pdfFindControls(v) })
	})
}

func (a *app) pdfPageControls(p *pdfViewer) {
	a.iconButton(iconChevronLeft(), locales.PdfPreviousPage(), false).
		Disabled(func() bool { a.uiChanges(); return p.page == 0 }).
		OnClick(func() { p.goPage(p.page - 1); a.changed() })
	ui.Text(func() string {
		a.uiChanges()
		return fmt.Sprintf("%d / %d", p.page+1, p.info.PageCount)
	}).Style(style.FontSize(12), style.FontFeatures("tnum"), style.SingleLine(true), style.TextAlign(style.Center), style.MinWidth(30), style.Padding(0, 3),
		style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }),
	)
	a.iconButton(iconChevronRight(), locales.PdfNextPage(), false).
		Disabled(func() bool { a.uiChanges(); return p.page+1 >= p.info.PageCount }).
		OnClick(func() { p.goPage(p.page + 1); a.changed() })
	a.iconButton(iconMinus(), locales.PdfZoomOut(), false).OnClick(func() { p.zoomBy(-1); a.changed() })
	a.barButton("pdf-fit", locales.PdfFit()).Tooltip(locales.FitToView()).OnClick(func() { p.zoomBy(0); a.changed() })
	a.iconButton(iconPlus(), locales.PdfZoomIn(), false).OnClick(func() { p.zoomBy(1); a.changed() })
}

func (a *app) pdfFindControls(v *viewer) {
	p := v.pdf
	step := func(by int) { p.stepMatch(by); a.changed() }
	ui.Row().Key("pdf-find-controls").Style(style.Grow(1), style.MinWidth(0), style.Gap(2), style.Align(style.Center)).Children(func() {
		var input ui.Element
		a.mediaField(func() bool { return input.Focused() }, 4).Children(func() {
			query := ui.NewSignal(p.query)
			in := ui.TextInputBase(query).Placeholder(locales.PdfFind())
			p.findInput = in
			input = a.textKeys(in.Element).Key("pdf-find").Style(style.Grow(1), style.MinWidth(12), style.FontSize(12.5)).Label(locales.PdfFind())
			if p.wantFind {
				p.wantFind = false
				input.AutoFocus()
				in.SetTextSelection(0, utf8.RuneCountInString(p.query))
			}
			ui.OnCleanup(func() {
				if p.findInput == in {
					p.findInput = nil
				}
			})
			in.OnChange(func() {
				p.query = query.Peek()
				p.find(a)
				a.changed()
			}).OnTextKey(func(k ui.TextKey) bool {
				switch k.Key {
				case ui.KeyEnter:
					step(enterStepMods(k.Mods))
				case ui.KeyEscape:
					query.Set("")
					p.query = ""
					p.find(a)
					v.focus()
					a.changed()
				default:
					return false
				}
				return true
			})
			ui.Text(func() string {
				a.uiChanges()
				switch {
				case p.searching:
					return locales.Loading()
				case p.searchErr:
					return locales.PdfSearchError()
				case p.query != "" && len(p.results.pages) == 0:
					return locales.FindNoResults()
				case len(p.results.pages) > 0:
					return locales.FindCount(p.hit+1, len(p.results.pages))
				}
				return ""
			}).Style(style.FontSize(11), style.FontFeatures("tnum"), style.SingleLine(true), style.MaxWidth(96),
				style.TextColor(func() style.Color {
					a.uiChanges()
					if p.searchErr {
						return a.pal.dangerFg
					}
					return a.pal.muted
				}),
			)
		})
		noMatches := func() bool { a.uiChanges(); return len(p.results.pages) == 0 }
		a.iconButton(iconArrowUp(), locales.FindPrevMatch(keyText("Shift+Enter")), false).Disabled(noMatches).OnClick(func() { step(-1) })
		a.iconButton(iconArrowDown(), locales.FindNextMatch(), false).Disabled(noMatches).OnClick(func() { step(1) })
	})
}

func (a *app) pdfCanvas(v *viewer, wide *ui.Signal[bool]) {
	p := v.pdf
	canvas := ui.Box().Key("pdf-canvas").Style(
		style.Grow(1), style.Width(style.Fill), style.MinHeight(0), style.Overflow(style.Clip),
		style.Cursor(func() style.CursorShape {
			a.uiChanges()
			switch {
			case p.dragging:
				return style.CursorGrabbing
			case p.zoom > 0:
				return style.CursorGrab
			}
			return style.CursorDefault
		}),
	).Label(locales.PdfLabel(v.name())).Focusable().FocusRing(false)
	v.retainPane(canvas)
	a.takeKeys(canvas, placeViewer, func(ev ui.InputEvent) bool {
		if p.input(ev) {
			a.changed()
			return true
		}
		return false
	})
	canvas.OnPointer(func(ev ui.PointerEvent) {
		if ev.Kind == ui.PointerPress {
			canvas.Focus()
		}
		if p.pointer(ev) {
			a.changed()
		}
	}).OnScroll(func(ev ui.ScrollEvent) bool {
		if p.scroll(ev) {
			a.changed()
			return true
		}
		return false
	}).OnPinch(func(ev ui.Pinch) {
		if p.hasPicture() {
			p.zoomAt(p.drawScale(float64(p.viewW), float64(p.viewH))*float64(ev.Scale), ev.X, ev.Y)
			a.changed()
		}
	})
	type layout struct {
		size     ui.Size
		revision uint64
	}
	size := canvas.Size()
	ui.Watch(func() layout {
		return layout{size.Get(), a.uiChanges()}
	}, func(next, _ layout) {
		if a.hidesMedia() {
			p.release()
			canvas.Repaint()
			return
		}
		p.open(a)
		p.viewW, p.viewH = next.size.Width, next.size.Height
		wide.Set(p.viewW >= 490)
		p.wantRaster(a)
		canvas.Repaint()
	})
	ui.OnCleanup(func() { p.dragging = false })
	canvas.Draw(func(pt *ui.Painter, area ui.Rect) { p.paint(pt, area, a.pal) })
	canvas.Children(func() {
		ui.Show(func() bool { a.uiChanges(); return p.openErr != nil }, func() { a.pdfOpenError(p) })
		ui.Show(func() bool { a.uiChanges(); return p.info.Locked }, func() { a.pdfUnlockForm(v) })
		ui.Show(func() bool {
			a.uiChanges()
			return p.session != nil && !p.info.Locked && p.info.PageCount == 0
		}, func() { a.viewEmpty("file-text", locales.PdfNoPages()) })
		ui.Show(func() bool { a.uiChanges(); return p.renderErr }, func() { a.viewEmpty("file-text", locales.PdfRenderError()) })
	})
}

func (a *app) pdfOpenError(p *pdfViewer) {
	label, actionLabel := locales.PdfReadError(), ""
	var action func()
	switch {
	case errors.Is(p.openErr, errRemotePDF):
		label, actionLabel = locales.PdfRemote(), locales.DownloadEllipsis()
		action = func() { a.askDownload(p.path) }
	case errors.Is(p.openErr, macos.ErrUnsupported):
		label, actionLabel = locales.PdfUnavailable(), locales.PdfOpenExternal()
		action = func() {
			path, err := filepath.Abs(p.path)
			if err == nil {
				a.services.OpenURL((&url.URL{Scheme: "file", Path: filepath.ToSlash(path)}).String())
			}
		}
	}
	ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.Gap(8), style.Padding(16)).Children(func() {
		ui.Text(label).Style(style.FontSize(13), style.TextColor(a.pal.muted), style.TextAlign(style.Center))
		if action != nil {
			a.barButton("pdf-open-external", actionLabel).OnClick(action)
		}
	})
}

func (a *app) pdfUnlockForm(v *viewer) {
	p := v.pdf
	password := ui.NewSignal("")
	submit := func() {
		p.password = password.Peek()
		password.Set("")
		p.unlock(a)
		a.changed()
	}
	busy := func() bool { a.uiChanges(); return p.unlocking }
	muted := func() style.Color { a.uiChanges(); return a.pal.muted }
	ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.Padding(16)).Children(func() {
		ui.Column().Style(style.Width(280), style.MaxWidth(style.Percent(100)), style.Gap(8), style.Align(style.Center)).Children(func() {
			ui.Icon(iconLock()).Style(style.FontSize(20), style.TextColor(muted))
			ui.Text(locales.PdfLocked()).Style(style.FontSize(13), style.TextColor(muted), style.TextAlign(style.Center))
			var input ui.Element
			a.mediaField(func() bool { return input.Focused() }, 8).Style(style.Width(style.Fill)).Children(func() {
				in := ui.TextInputBase(password).Password(true).Placeholder(locales.PdfPassword()).OnSubmit(submit)
				input = a.textKeys(in.Element).Key("pdf-password").
					Style(style.Grow(1), style.MinWidth(0), style.FontSize(12.5)).
					Disabled(busy).Label(locales.PdfPassword())
			})
			a.barButton("pdf-unlock", locales.PdfUnlock()).Disabled(busy).OnClick(submit)
			ui.Show(func() bool { a.uiChanges(); return p.unlockErr != nil }, func() {
				ui.Text(func() string {
					a.uiChanges()
					if errors.Is(p.unlockErr, macos.ErrPassword) {
						return locales.PdfWrongPassword()
					}
					return locales.PdfReadError()
				}).Style(style.FontSize(12), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.dangerFg }), style.TextAlign(style.Center))
			})
		})
	})
}

// mediaField is the shared chrome for the text controls above a media viewer.
func (a *app) mediaField(focused func() bool, right float32) ui.Element {
	return ui.Row().Style(style.Grow(1), style.MinWidth(0), style.Height(26), style.Padding(0, right, 0, 8), style.Gap(4), style.Align(style.Center), style.Radius(5), style.BorderWidth(1),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }),
		style.BorderColor(func() style.Color {
			a.uiChanges()
			if focused() {
				return a.pal.accentDim
			}
			return a.pal.border
		}),
		fieldFocus,
	)
}
