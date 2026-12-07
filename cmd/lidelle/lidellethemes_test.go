package main

import (
	"fmt"
	"testing"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

func TestLidelleThemeContrast(t *testing.T) {
	for _, id := range []string{themeAyuLight, themeArcaea, themeGXCharcoal} {
		t.Run(id, func(t *testing.T) {
			p := paletteFor(id, false)
			if p != paletteFor(id, true) || p.dark != (themeSource(id, "") == mygo.ThemeDark) {
				t.Fatal("native and editor appearance differ")
			}
			check := func(role string, color style.Color, backgrounds ...style.Color) {
				t.Helper()
				for _, back := range backgrounds {
					if ratio := contrast(color.Over(back), back); ratio < 4.5 {
						t.Errorf("%s on %v has %.2f:1 contrast", role, back, ratio)
					}
				}
			}
			chrome := []style.Color{p.chrome, p.editor, p.panel, p.status, p.surface, p.surfaceHover, p.surfacePressed,
				p.active.Over(p.chrome), p.hover.Over(p.chrome)}
			for role, color := range map[string]style.Color{
				"text": p.text, "muted": p.muted, "faint": p.faint, "accent": p.accent,
				"added": p.addedFg, "removed": p.removedFg, "warning": p.modifiedFg, "error": p.dangerFg,
			} {
				check(role, color, chrome...)
			}
			check("status", p.statusFg, p.status)
			check("gutter", p.gutter, p.editor, p.line.Over(p.editor))
			check("active gutter", p.gutterNow, p.editor, p.line.Over(p.editor))
			check("accent control", p.fillText, p.fill, p.fillHover, p.fillPressed)
			check("danger control", p.dangerText, p.dangerFill, p.dangerHover, p.dangerPressed)
			check("tooltip", p.inverseText, p.inverse)
			for index, color := range p.syntax {
				check(fmt.Sprintf("syntax %d", index), color, p.editor, p.selected, p.selectedDim, p.matchNow.Over(p.editor))
			}
			for index, color := range p.ansi {
				check(fmt.Sprintf("terminal %d", index), color, p.editor, p.panel)
			}
		})
	}
	if paletteFor("", false) != lightPal || paletteFor("", true) != darkPal {
		t.Fatal("default Lidelle appearances changed")
	}
}

func TestLidelleThemeCards(t *testing.T) {
	ph := newPrefsHarness(t)
	for _, card := range []struct{ name, id string }{
		{"Ayu Light", themeAyuLight}, {"Arcaea (Tairitsu)", themeArcaea}, {"GX Charcoal", themeGXCharcoal},
	} {
		if err := ph.pt.Click(card.name); err != nil {
			t.Fatal(err)
		}
		ph.frames()
		if ph.m.s.Theme != card.id || *paletteFor(card.id, true) != *ph.w.pal {
			t.Fatalf("%s selected %q", card.name, ph.m.s.Theme)
		}
	}
	for _, appearance := range []string{"light", "dark"} {
		name := "Lidelle " + prefOption("appearance", appearance)
		if err := ph.pt.Click(name); err != nil {
			t.Fatal(err)
		}
		ph.frames()
		if ph.m.s.Theme != "" || ph.m.s.Appearance != appearance || ph.w.pal.dark != (appearance == "dark") {
			t.Fatalf("%s selected theme %q, appearance %q", name, ph.m.s.Theme, ph.m.s.Appearance)
		}
	}
}

func TestSidebarVibrancyPreference(t *testing.T) {
	ph := newPrefsHarness(t)
	if ph.m.s.SidebarVibrancy {
		t.Fatal("the material is enabled by default")
	}
	label := locales.PrefTitleSidebarVibrancy()
	ph.w.query = label
	ph.frames()
	ph.w.firstH.Focus()
	ph.frames()
	if !ph.pt.Focused(label) {
		t.Fatal("the Appearance switch could not be focused")
	}
	ph.pt.Key(0, ui.KeySpace)
	ph.frames()
	if !ph.m.s.SidebarVibrancy {
		t.Fatal("the Appearance switch did not enable the material")
	}
}

func TestLidelleBilingualCommandPalette(t *testing.T) {
	old := i18n.Locale()
	t.Cleanup(func() { i18n.SetLocaleFunc(func() string { return old }) })
	for _, lang := range []string{"en", "zh-Hans", "ja"} {
		t.Run(lang, func(t *testing.T) {
			i18n.SetLocaleFunc(func() string { return lang })
			hs := newHarness(t, true)
			entries := hs.a.paletteEntries()
			for _, command := range []struct{ id, en, zh string }{
				{"file.openAsHex", "Open as Hex", "以十六进制打开"},
				{"view.filterExplorer", "Filter Explorer", "筛选资源管理器"},
				{"view.zoomPane", "Zoom Pane", "最大化窗格"},
			} {
				for _, query := range []string{command.en, command.zh} {
					hits := paletteMatches(entries, query)
					if len(hits) == 0 || entries[hits[0].Index].id != command.id {
						t.Errorf("%q did not find %s first", query, command.id)
					}
				}
			}
		})
	}
}
