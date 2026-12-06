package main

import (
	"strings"
	"testing"

	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

func TestWave2APaletteDiscoversAndReleasesCommands(t *testing.T) {
	locale := i18n.Locale()
	t.Cleanup(func() { i18n.SetLocaleFunc(func() string { return locale }) })
	i18n.SetLocaleFunc(func() string { return "ja" })
	hs, d := editHarness(t, "sample.json", ` { "count" : 2 } `)
	a := hs.a
	if a.quick.extendedPalette || a.palette != nil {
		t.Fatal("opening a document built an extended command list")
	}
	for _, cmd := range a.commands() {
		if cmd.id == cmdMinifyJSON || cmd.id == cmdSignatureHelp || cmd.id == cmdQuickFix ||
			cmd.id == cmdRelatedFile || cmd.id == cmdAddCursorsToLineEnds || cmd.id == cmdEditorConfig {
			t.Fatalf("base command list includes %s", cmd.id)
		}
	}

	a.run("go.commands")
	hs.settle()
	hs.tt.Type("Minify JSON")
	hs.settle()
	if len(a.quick.results) == 0 {
		t.Fatal("the Japanese palette did not match the English name")
	}
	entry := a.palette[a.quick.results[a.quick.sel].Index]
	if entry.id != cmdMinifyJSON || !strings.Contains(entry.title, locales.In("ja").Wave2A(locales.MinifyJSON)) {
		t.Fatalf("palette selected %+v", entry)
	}
	hs.key(0, ui.KeyEnter)
	expectText(t, d, `{"count":2}`)
	if a.quick.open || a.quick.extendedPalette || a.palette != nil || a.quick.results != nil {
		t.Fatal("the palette retained the Wave 2 rows after running the command")
	}
}
