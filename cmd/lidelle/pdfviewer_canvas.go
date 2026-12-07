package main

import (
	"math"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/platform/macos"
)

func (p *pdfViewer) paper(area ui.Rect) ui.Rect {
	w, h := p.frame.shape.Size()
	scale := p.drawScale(float64(area.W), float64(area.H))
	pw, ph := float32(w*scale), float32(h*scale)
	limitX := max(0, (pw-area.W)/2+pdfPaperPad)
	limitY := max(0, (ph-area.H)/2+pdfPaperPad)
	p.panX, p.panY = clamp(p.panX, -limitX, limitX), clamp(p.panY, -limitY, limitY)
	return ui.Rect{X: area.X + (area.W-pw)/2 + p.panX, Y: area.Y + (area.H-ph)/2 + p.panY, W: pw, H: ph}
}

func (p *pdfViewer) paint(pt *ui.Painter, area ui.Rect, pal *palette) {
	if p.frame.picture == nil || p.frame.page != p.page {
		return
	}
	paper := p.paper(area)
	marks := p.results.marks[p.page]
	if p.revealHit {
		for _, mark := range marks {
			if mark.hit != p.hit {
				continue
			}
			rect := pdfMarkRect(p.frame.shape, mark.box, paper)
			if shown := intersect(rect, area); shown.W < rect.W || shown.H < rect.H {
				p.panX += area.X + area.W/2 - rect.X - rect.W/2
				p.panY += area.Y + area.H/2 - rect.Y - rect.H/2
				paper = p.paper(area)
			}
			break
		}
		p.revealHit = false
	}
	visible := intersect(paper, area)
	if visible.W <= 0 || visible.H <= 0 {
		return
	}
	pt.Clip(visible, 0, func() {
		pt.Image(p.frame.picture, paper, ui.FillBox)
		for _, mark := range marks {
			rect := pdfMarkRect(p.frame.shape, mark.box, paper)
			if rect.W <= 0 || rect.H <= 0 {
				continue
			}
			if mark.hit == p.hit {
				pt.Fill(rect, pal.matchNow, 1)
				pt.Border(rect, pal.matchRing, 1, 1)
			} else {
				pt.Fill(rect, pal.match, 1)
			}
		}
	})
	pt.Border(ui.Rect{X: paper.X - 1, Y: paper.Y - 1, W: paper.W + 2, H: paper.H + 2}, pal.border, 1, 0)
}

// PDFKit reports coordinates in the unrotated crop box, with Y up.
func pdfMarkRect(shape macos.PDFPageGeometry, box macos.PDFRect, at ui.Rect) ui.Rect {
	toPaper := func(x, y float64) (float32, float32) {
		u := (x - shape.Crop.X) / shape.Crop.Width
		v := (y - shape.Crop.Y) / shape.Crop.Height
		switch (shape.Rotation%360 + 360) % 360 {
		case 90:
			u, v = v, u
		case 180:
			u = 1 - u
		case 270:
			u, v = 1-v, 1-u
		default:
			v = 1 - v
		}
		return clamp(float32(u), 0, 1) * at.W, clamp(float32(v), 0, 1) * at.H
	}
	x0, y0 := toPaper(box.X, box.Y)
	x1, y1 := toPaper(box.X+box.Width, box.Y+box.Height)
	return ui.Rect{
		X: at.X + min(x0, x1), Y: at.Y + min(y0, y1),
		W: max(x0, x1) - min(x0, x1), H: max(y0, y1) - min(y0, y1),
	}
}

func (p *pdfViewer) zoomAt(scale float64, x, y float32) {
	old := p.drawScale(float64(p.viewW), float64(p.viewH))
	p.zoom = math.Max(float64(zoomSteps[0]), math.Min(scale, pdfMaxZoom))
	fromX, fromY := x-p.viewW/2, y-p.viewH/2
	p.panX = fromX - (fromX-p.panX)*float32(p.zoom/old)
	p.panY = fromY - (fromY-p.panY)*float32(p.zoom/old)
}

func (p *pdfViewer) input(ev ui.InputEvent) bool {
	if !p.ready() || ev.Kind != ui.InputKeyDown || ev.Mods != 0 {
		return false
	}
	switch ev.Key {
	case ui.KeyLeft, ui.KeyPageUp:
		p.goPage(p.page - 1)
	case ui.KeyRight, ui.KeyPageDown:
		p.goPage(p.page + 1)
	default:
		return false
	}
	return true
}

func (p *pdfViewer) hasPicture() bool {
	return p.ready() && p.frame.picture != nil && p.frame.page == p.page
}

func (p *pdfViewer) scroll(ev ui.ScrollEvent) bool {
	if !p.hasPicture() {
		return false
	}
	if ev.Mods&(ui.Cmd|ui.Ctrl) != 0 && !ev.Momentum {
		p.zoomAt(p.drawScale(float64(p.viewW), float64(p.viewH))*math.Exp(-float64(ev.DY)*0.004), ev.X, ev.Y)
		return true
	}
	if p.zoom > 0 {
		p.panX -= ev.DX
		p.panY -= ev.DY
		return true
	}
	return false
}

func (p *pdfViewer) pointer(ev ui.PointerEvent) bool {
	switch ev.Kind {
	case ui.PointerPress:
		if p.hasPicture() && ev.Button == 0 && p.zoom > 0 {
			p.dragging, p.dragX, p.dragY = true, ev.X, ev.Y
			return true
		}
	case ui.PointerMove:
		if p.dragging {
			p.panX, p.panY = p.panX+ev.X-p.dragX, p.panY+ev.Y-p.dragY
			p.dragX, p.dragY = ev.X, ev.Y
			return true
		}
	case ui.PointerRelease, ui.PointerCancel:
		if p.dragging {
			p.dragging = false
			return true
		}
	}
	return false
}
