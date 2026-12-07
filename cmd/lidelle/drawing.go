package main

import (
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func paintText(p *ui.Painter, x, y float32, text string, size float32, color style.Color) {
	p.Text(p.ShapeText(text, style.FontSize(size), 0), x, y, color)
}
