package main

import (
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/highlight"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// themeChoice is a theme of the box of the color themes: its id in the
// settings, its name and what it looks like, in a few words.
type themeChoice struct {
	id    string
	name  func() string
	about func() string
}

var builtinThemes = []themeChoice{
	{"", func() string { return "Lidelle" }, locales.ThemeAboutLidelle},
	{themeMatrix, locales.CmdViewThemeMatrix, locales.ThemeAboutMatrix},
	{themeClaude, func() string { return "Claude" }, locales.ThemeAboutClaude},
	{themeQoder, func() string { return "Qoder" }, locales.ThemeAboutQoder},
	{themeGrokBot, func() string { return "Grok Bot" }, locales.ThemeAboutGrokBot},
	{themeCursor, func() string { return "Cursor" }, locales.ThemeAboutCursor},
	{themePurpleGold, locales.CmdViewThemePurpleGold, locales.ThemeAboutPurpleGold},
	{themePumpkin, locales.CmdViewThemePumpkin, locales.ThemeAboutPumpkin},
	{themeWitchsBrew, locales.CmdViewThemeWitchsBrew, locales.ThemeAboutWitchsBrew},
	{themeBloodMoon, locales.CmdViewThemeBloodMoon, locales.ThemeAboutBloodMoon},
	{themeGTAVI, func() string { return "GTA VI" }, locales.ThemeAboutGTAVI},
	{themeAyuLight, locales.PrefOptThemeAyulight, locales.ThemeAboutAyuLight},
	{themeArcaea, locales.PrefOptThemeArcaeatairitsu, locales.ThemeAboutArcaea},
	{themeGXCharcoal, locales.PrefOptThemeGxcharcoal, locales.ThemeAboutGXCharcoal},
}

// themeAppearances are the appearances the box chooses between, as the
// settings name them, in the order of its switch.
var themeAppearances = []string{"", "light", "dark"}

// themePicker is the box of the color themes. The window takes each theme
// as the choice moves to it, and each appearance as it is switched to:
// Return keeps them, and Escape goes back to those the box opened on.
type themePicker struct {
	open  bool
	query string
	sel   int
	// wasTheme and wasAppearance are the settings' as the box opened.
	wasTheme, wasAppearance string
	results                 []workspace.Match // the themes the query matches
	shown                   string            // the query the results are of
	stale                   bool
}

// openThemePicker shows the box of the color themes, on the window's.
func (a *app) openThemePicker() {
	a.themes = themePicker{open: true, stale: true, wasTheme: a.settings.Theme, wasAppearance: a.settings.Appearance}
}

// closeThemePicker hides the box: keep keeps the theme and the appearance
// it shows, or else the window goes back to those it opened on.
func (a *app) closeThemePicker(keep bool) {
	tp := &a.themes
	if !tp.open {
		return
	}
	tp.open = false
	switch {
	case keep && (a.settings.Theme != tp.wasTheme || a.settings.Appearance != tp.wasAppearance):
		a.themeChanged()
	case !keep:
		a.previewTheme(tp.wasTheme, tp.wasAppearance)
	}
	if a.focus != paneTerminal {
		a.focusColumn()
	}
}

// previewTheme shows the windows in a theme and an appearance without
// saving them in the settings. This window goes to it at once, rather
// than fading, as the keys go through the themes.
func (a *app) previewTheme(theme, appearance string) {
	if a.settings.Theme == theme && a.settings.Appearance == appearance {
		return
	}
	a.fade.snap = true
	a.settings.Theme, a.settings.Appearance = theme, appearance
	a.host.setTheme(theme, appearance)
}

// previewChoice shows the windows in the theme of a row of the results.
func (a *app) previewChoice(i int) {
	tp := &a.themes
	if i < 0 || i >= len(tp.results) {
		return
	}
	a.previewTheme(allThemes()[tp.results[i].Index].id, a.settings.Appearance)
}

// switchAppearance moves the appearance by by along the box's switch.
func (a *app) switchAppearance(by int) {
	i := 0
	for j, ap := range themeAppearances {
		if ap == a.settings.Appearance {
			i = j
		}
	}
	i = min(max(i+by, 0), len(themeAppearances)-1)
	a.previewTheme(a.settings.Theme, themeAppearances[i])
}

// themePickerView shows the box of the color themes while it is open.
func (a *app) themePickerView() {
	ui.Show(func() bool { a.uiChanges(); return a.themes.open }, a.themeSheet)
}

func (a *app) themeSheet() {
	tp := &a.themes
	value := ui.NewSignal(tp.query)
	refresh := func() {
		if !tp.stale && tp.shown == tp.query {
			return
		}
		query := strings.TrimSpace(tp.query)
		themes := allThemes()
		names := make([]string, len(themes))
		for i, t := range themes {
			names[i] = t.name()
		}
		tp.results = workspace.Fuzzy(names, query, len(names))
		if query == "" {
			tp.results = tp.results[:0]
			for i := range names {
				tp.results = append(tp.results, workspace.Match{Index: i})
			}
		}
		tp.sel = 0
		for i, m := range tp.results {
			if themes[m.Index].id == a.settings.Theme {
				tp.sel = i
				break
			}
		}
		tp.shown, tp.stale = tp.query, false
		a.previewChoice(tp.sel)
	}
	ui.Watch(a.uiChanges, func(_, _ uint64) { value.Set(tp.query); refresh() })
	a.modalSheet(func() bool { a.closeThemePicker(false); return true }, func(box ui.Element) {
		box.Style(style.Width(560), style.Overflow(style.Clip)).Label(locales.ThemeLabel()).Children(func() {
			a.pickerTextField(value, "theme-input", locales.ThemeLabel, locales.ThemePlaceholder, func() *ui.SVG { return iconSparkles() }, func() {
				tp.query = value.Peek()
				refresh()
				a.changed()
			}, func(k ui.TextKey) bool {
				switch k.Key {
				case ui.KeyDown:
					tp.sel = min(tp.sel+1, max(0, len(tp.results)-1))
					a.previewChoice(tp.sel)
				case ui.KeyUp:
					tp.sel = max(tp.sel-1, 0)
					a.previewChoice(tp.sel)
				case ui.KeyLeft, ui.KeyRight:
					if tp.query != "" || k.Mods != 0 {
						return false
					}
					if k.Key == ui.KeyLeft {
						a.switchAppearance(-1)
					} else {
						a.switchAppearance(1)
					}
				case ui.KeyEnter:
					a.closeThemePicker(true)
				default:
					return false
				}
				a.changed()
				return true
			}, a.appearanceSwitch)
			ui.DynamicOn(func() string { a.uiChanges(); return tp.shown }, func(_ string) {
				if len(tp.results) == 0 {
					ui.Text(locales.ThemeNoMatches()).Style(style.FontSize(13), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.Padding(12, 16))
					return
				}
				ui.ScrollView().Key("theme-results").Style(style.MaxHeight(420), style.Padding(6)).Children(func() {
					for i := range tp.results {
						a.themeRow(i)
					}
				})
			})
			a.themeFooter()
		})
	})
}

// appearanceSwitch switches between system, light and dark appearance.
func (a *app) appearanceSwitch() {
	value := ui.NewSignal(0)
	ui.Watch(func() string { a.uiChanges(); return a.settings.Appearance }, func(ap, _ string) {
		for i, name := range themeAppearances {
			if ap == name {
				value.Set(i)
				break
			}
		}
	})
	ui.Segmented(value, locales.CmdViewAppearanceSystem(), locales.CmdViewAppearanceLight(), locales.CmdViewAppearanceDark()).
		Key("theme-appearance").Style(style.FontSize(12), style.NoShrink(true)).Label(locales.ThemeAppearance()).
		Disabled(func() bool { a.uiChanges(); return alwaysDark(a.settings.Theme) || a.settings.Theme == themeAyuLight }).
		Tooltip(func() string {
			a.uiChanges()
			if alwaysDark(a.settings.Theme) {
				return locales.ThemeAlwaysDark()
			}
			if a.settings.Theme == themeAyuLight {
				return locales.ThemeAlwaysLight()
			}
			return ""
		}).OnChange(func() {
		a.previewTheme(a.settings.Theme, themeAppearances[value.Peek()])
		a.changed()
	})
}

// themeFooter is the box's foot, with its keys.
func (a *app) themeFooter() {
	ui.Row().Style(style.Height(30), style.Padding(0, 14), style.Gap(14), style.Align(style.Center), style.Background(func() style.Color { a.uiChanges(); return a.pal.hover }), style.BorderColor(func() style.Color { a.uiChanges(); return a.pal.border }), style.BorderWidth(1, 0, 0, 0)).Children(func() {
		hint := func(keys, label string) {
			ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
				a.keycaps(keys)
				ui.Text(label).Style(style.FontSize(11.5), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.SingleLine(true))
			})
		}
		hint("↑↓", locales.QuickNavigate())
		hint("←→", locales.ThemeAppearance())
		hint("⏎", locales.ThemeKeep())
		hint("esc", locales.QuickClose())
	})
}

// themeRow is a row of the box of the color themes: a little window in
// the theme's colors, with its character, its name with the characters
// the query matched in the accent color, what it looks like, and a check
// on the theme the box opened on.
func (a *app) themeRow(i int) {
	tp := &a.themes
	m := tp.results[i]
	t := allThemes()[m.Index]
	on := func() bool { a.uiChanges(); return i == tp.sel }
	a.pickerOption("theme:"+t.id, t.name(), on, func(_ ui.Modifiers) {
		tp.sel = i
		a.previewChoice(i)
		a.closeThemePicker(true)
		a.changed()
	}, func() {
		a.themeSwatch(t.id, on)
		ui.Column().Style(style.Grow(1), style.Shrink(1), style.Gap(2)).Children(func() {
			ui.Spans(func() []ui.Span { a.uiChanges(); return a.matchSpans(t.name(), 0, m.Positions, a.pal.text) }).Style(style.FontSize(13.5), style.FontWeight(550), style.SingleLine(true))
			ui.Text(t.about()).Style(style.FontSize(12), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.SingleLine(true), style.Shrink(1))
		})
		if t.id == tp.wasTheme {
			ui.Icon(iconCheck()).Key("theme-check").Style(style.FontSize(14), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.accent }), dotPop)
		}
	}).Style(style.Padding(6, 8), style.Gap(12), style.Radius(8))
}

// Sizes of a theme's little window.
const swatchW, swatchH = 92, 56

// themeSwatch draws a little window in a theme's colors, in the
// appearance the window is in: its sidebar, a few lines of code, the
// caret, and the theme's character at the side. The chosen row's
// character blinks and bobs, as in the status bar.
func (a *app) themeSwatch(theme string, chosen func() bool) {
	dark := func() bool {
		a.uiChanges()
		switch a.settings.Appearance {
		case "light":
			return false
		case "dark":
			return true
		}
		return a.pal.dark
	}
	pal := ui.NewMemo(func() *palette { return paletteFor(theme, dark()) })
	m := themeMascotOf(theme)
	el := ui.Box().Key("swatch").Style(style.Width(swatchW), style.Height(swatchH), style.NoShrink(true), style.Radius(7), style.BorderWidth(1), style.Overflow(style.Clip),
		style.Background(func() style.Color { return pal.Get().editor }), style.BorderColor(func() style.Color { return pal.Get().border }),
		ui.Animate(&ui.Transition{Animation: motionAnimation(paletteFadeFor), Colors: true}),
	)
	var live bool
	var colors *palette
	ui.Watch(func() struct {
		pal  *palette
		live bool
	} {
		return struct {
			pal  *palette
			live bool
		}{pal.Get(), chosen() && !a.mascotStill()}
	}, func(now, _ struct {
		pal  *palette
		live bool
	}) {
		colors, live = now.pal, now.live
		el.Repaint()
	})
	el.Draw(func(pt *ui.Painter, r ui.Rect) { paintSwatch(pt, r, colors, m, 1, live) })
}

// paintSwatch paints a theme's little window in r, of the palette q and
// the character m, nil for none, at k times the size of the box's: live
// has the character blink and bob.
func paintSwatch(pt *ui.Painter, r ui.Rect, q *palette, m *mascot, k float32, live bool) {
	at := func(x, y, w, h float32) ui.Rect { return ui.Rect{X: r.X + x*k, Y: r.Y + y*k, W: w * k, H: h * k} }
	// The sidebar, floating at the side, and the tab strip.
	pt.Fill(ui.Rect{X: r.X + 3*k, Y: r.Y + 3*k, W: 16 * k, H: r.H - 6*k}, q.chrome, 4*k)
	pt.Fill(at(6, 7, 10, 2.5), q.muted.Alpha(0.6), 1.25*k)
	pt.Fill(at(6, 12, 8, 2.5), q.accent, 1.25*k)
	pt.Fill(at(6, 17, 9, 2.5), q.muted.Alpha(0.6), 1.25*k)
	// Code, a run of words to a line in the colors of the syntax.
	s := q.syntax
	lines := [][]struct {
		w   float32
		col style.Color
	}{
		{{9, s[highlight.Keyword]}, {14, s[highlight.Function]}},
		{{6, s[highlight.Keyword]}, {15, s[highlight.String]}},
		{{8, s[highlight.Variable]}, {10, s[highlight.Type]}, {6, s[highlight.Number]}},
		{{18, s[highlight.Comment]}},
	}
	for li, words := range lines {
		x, y := float32(24), 10+float32(li)*9.5
		if li == 1 || li == 2 {
			x += 4
		}
		for _, wd := range words {
			pt.Fill(at(x, y, wd.w, 3), wd.col, 1.5*k)
			x += wd.w + 2.5
		}
		if li == 2 {
			// The caret, after the last word.
			pt.Fill(at(x, y-1.5, 1.2, 6), q.accent, 0)
		}
	}
	if m == nil {
		return
	}
	cell := 1.25 * k
	mw, mh := m.size(cell)
	var pose mascotPose
	if live {
		var hold time.Duration
		pose, hold = poseAt(pt.Now(), false)
		pt.RepaintAfter(hold)
	}
	m.draw(q, pt, ui.Rect{X: r.X + r.W - mw - 5*k, Y: r.Y + r.H - mh - 3*k, W: mw, H: mh}, cell, q.editor, pose)
}
