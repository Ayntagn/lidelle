package main

import (
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

func editorFontStyle(f ui.Font) style.Attr {
	return style.Of(style.Font(f.Family), style.FontSize(f.Size), style.FontWeight(style.Weight(f.Weight)),
		style.Italic(f.Italic), style.FontFeatures(f.Features))
}

func editorTextSize(text string, look style.Attr, width float32) (float32, float32) {
	l := ui.ShapeText(text, look, width)
	return l.Width, l.Height
}

func measureEditorText(theme *ui.Theme, width float32, spans ...ui.Span) (float32, float32) {
	l := ui.ShapeRichText(spans, style.Of(style.Font(theme.Font), style.FontSize(theme.FontSize)), width)
	return l.Width, l.Height
}
