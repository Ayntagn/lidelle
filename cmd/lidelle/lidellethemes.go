package main

import (
	"github.com/egoist/mygo/style"

	"lidelle/internal/highlight"
)

type lidelleSwatches struct {
	editor, chrome, panel, status, surface, border string
	text, muted, gutter, selection, accent         string
	added, changed, removed, warning               string
	str, keyword, typ, number, function, comment   string
}

var ayuLightPal = lidellePalette(lightPalette(), lidelleSwatches{
	editor: "#fafafa", chrome: "#f2f3f4", panel: "#f0f2f4", status: "#f2f3f4", surface: "#fafafa", border: "#dfe3e7",
	text: "#5c6166", muted: "#5e656d", gutter: "#5e656d", selection: "#d1e4f4", accent: "#ff9940",
	added: "#597700", changed: "#1772b2", removed: "#b42318", warning: "#875011",
	str: "#597700", keyword: "#b54f05", typ: "#9a600b", number: "#8954bd", function: "#1772b2", comment: "#6b6d72",
})

var arcaeaPal = lidellePalette(darkPalette(), lidelleSwatches{
	editor: "#1c1c1c", chrome: "#211d22", panel: "#272027", status: "#2e222f", surface: "#39263a", border: "#413442",
	text: "#bdbcdb", muted: "#b588b9", gutter: "#b588b9", selection: "#3c3c42", accent: "#65b8dc",
	added: "#70c184", changed: "#4f9dc4", removed: "#cc7f65", warning: "#cccc4f",
	str: "#4f9dc4", keyword: "#c669b2", typ: "#4f9dc4", number: "#a57eb3", function: "#4f9dc4", comment: "#898997",
})

var gxCharcoalPal = lidellePalette(darkPalette(), lidelleSwatches{
	editor: "#161618", chrome: "#19191c", panel: "#1d1d1f", status: "#161618", surface: "#29282d", border: "#36353b",
	text: "#e6e6ea", muted: "#908f94", gutter: "#908f94", selection: "#29282d", accent: "#8092f8",
	added: "#93cf99", changed: "#82b4f8", removed: "#f1948f", warning: "#f4cc77",
	str: "#93cf99", keyword: "#a6a8ff", typ: "#82b4f8", number: "#f4cc77", function: "#7ccad6", comment: "#8e8d94",
})

func lidellePalette(p *palette, s lidelleSwatches) *palette {
	p.editor, p.chrome, p.panel, p.status = style.Hex(s.editor), style.Hex(s.chrome), style.Hex(s.panel), style.Hex(s.status)
	p.surface, p.border, p.selection = style.Hex(s.surface), style.Hex(s.border), style.Hex(s.selection)
	p.surfaceHover = p.hover.Over(p.surface)
	p.surfacePressed = p.hover.Over(p.surfaceHover)
	p.active = style.Hex(s.accent).Alpha(0.12)
	p.added, p.changed, p.removed, p.modified = style.Hex(s.added), style.Hex(s.changed), style.Hex(s.removed), style.Hex(s.warning)
	p.danger = p.removed
	p.match = p.modified.Alpha(0.16)
	p.matchNow = p.modified.Alpha(0.25)
	p.matchRing = p.modified
	p.derive()
	chrome := []style.Color{p.editor, p.chrome, p.panel, p.status, p.surface, p.surfaceHover, p.surfacePressed,
		p.active.Over(p.chrome), p.active.Over(p.editor), p.hover.Over(p.chrome), p.hover.Over(p.editor)}
	editor := []style.Color{p.editor, p.selected, p.selectedDim, p.line.Over(p.editor), p.match.Over(p.editor), p.matchNow.Over(p.editor), p.word.Over(p.editor)}
	p.text = legible(style.Hex(s.text), p.dark, append(chrome, editor...)...)
	p.muted = legible(style.Hex(s.muted), p.dark, chrome...)
	p.faint = legible(p.faint, p.dark, chrome...)
	p.gutter = legible(style.Hex(s.gutter), p.dark, editor...)
	p.gutterNow, p.statusFg = p.text, p.muted
	p.accent = legible(style.Hex(s.accent), p.dark, chrome...)
	p.accentDim = p.accent.Alpha(0.55)
	p.fill = p.accent
	p.fillHover, p.fillPressed = p.fill.Mix(black, 0.10), p.fill.Mix(black, 0.18)
	if p.dark {
		p.fillText = black
		p.fillHover = p.fill.Mix(white, 0.10)
		p.fillPressed = p.fill.Mix(white, 0.18)
	}
	p.inverse, p.inverseText = p.surfacePressed, p.text
	p.syntax[highlight.Plain], p.syntax[highlight.Variable] = p.text, p.text
	p.syntax[highlight.String], p.syntax[highlight.Keyword] = style.Hex(s.str), style.Hex(s.keyword)
	p.syntax[highlight.Type], p.syntax[highlight.Number] = style.Hex(s.typ), style.Hex(s.number)
	p.syntax[highlight.Function], p.syntax[highlight.Comment] = style.Hex(s.function), style.Hex(s.comment)
	p.syntax[highlight.Constant] = p.syntax[highlight.Number]
	p.syntax[highlight.Heading] = p.syntax[highlight.Function]
	p.syntax[highlight.Attribute] = p.syntax[highlight.Type]
	p.syntax[highlight.Tag] = p.syntax[highlight.Keyword]
	p.syntax[highlight.Inserted], p.syntax[highlight.Deleted] = p.added, p.removed
	p.derive()
	p.modifiedFg = legible(p.modifiedFg, p.dark, chrome...)
	p.addedFg = legible(p.addedFg, p.dark, chrome...)
	p.removedFg = legible(p.removedFg, p.dark, chrome...)
	p.dangerFg = legible(p.dangerFg, p.dark, chrome...)
	p.dangerText = legible(p.dangerText, true, p.dangerFill, p.dangerHover, p.dangerPressed)
	for kind, color := range p.syntax {
		p.syntax[kind] = legible(color, p.dark, editor...)
	}
	for i, color := range p.ansi {
		p.ansi[i] = legible(color, p.dark, p.editor, p.panel)
	}
	return p
}
