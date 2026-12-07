package main

import (
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/highlight"
	"lidelle/internal/settings"
	"lidelle/locales"
)

// The controls of the settings window beyond the theme's widgets: the
// themes as little windows, sliders for the numbers, a switch of a few
// options, the code in the fonts chosen, and the toasts that undo.

// The size of a theme's little window in the settings window.
const themeTileW, themeTileH = 116, 70

// themeRing is the identity of the ring around the theme chosen, which
// slides from tile to tile as the choice moves.
type themeRing struct{}

type themeTile struct {
	themeChoice
	appearance string
}

func preferenceThemeTiles() []themeTile {
	themes := allThemes()
	lidelle := themes[0]
	dark, light := lidelle, lidelle
	dark.name = locales.ThemeLidelleDark
	light.name = locales.ThemeLidelleLight
	tiles := []themeTile{{dark, "dark"}, {light, "light"}}
	var other []themeTile
	for _, theme := range themes[1:] {
		tile := themeTile{themeChoice: theme}
		switch theme.id {
		case themeAyuLight, themeArcaea, themeGXCharcoal:
			tiles = append(tiles, tile)
		default:
			other = append(other, tile)
		}
	}
	return append(tiles, other...)
}

// themeTiles chooses the theme from a little window of each, in the
// appearance the settings window is in: the one chosen ringed, the ring
// sliding to the one clicked as every window fades to it. The arrows move
// the choice while a tile has the keyboard.
func (w *prefsWindow) themeTiles(chosen string) {
	c, p := ui.Current(), w.pal
	choices := preferenceThemeTiles()
	dark := func() bool {
		w.changes()
		switch w.m.s.Appearance {
		case "light":
			return false
		case "dark":
			return true
		}
		return c.Theme().Dark
	}
	current := func() int {
		id := w.m.s.Theme
		if id == "" {
			id = chosen
		}
		isDark := dark()
		for i, t := range choices {
			if t.id == id && (t.appearance == "" || (t.appearance == "dark") == isDark) {
				return i
			}
		}
		return 0
	}
	selected := prefSignal(current, func(a, b int) bool { return a == b }, func(i int) {
		if i < 0 || i >= len(choices) {
			return
		}
		choice := choices[i]
		prefs := w.m.s.Prefs
		prefs.Theme = choice.id
		if choice.appearance != "" {
			prefs.Appearance = choice.appearance
		}
		w.m.reload(prefs)
		w.m.s.Changed()
		w.changed()
	})
	tiles := ui.SegmentedBase(selected)
	tiles.Group.Key("prefs-themes").Style(style.Wrap(true), style.Gap(10)).Label(prefTitle("theme")).Children(func() {
		for i, t := range choices {
			on := func() bool { return i == selected.Get() }
			tile := tiles.Segment().Style(style.Direction(style.Vertical), style.Width(themeTileW), style.Gap(7), style.Align(style.Center),
				style.Hover(style.Y(-2)), style.Pressed(style.Scale(0.97)), ui.Animate(&ui.Transition{Animation: ui.Snappy, Pose: true})).
				Label(t.name()).Tooltip(t.about()).FocusRing(false)
			if i == selected.Peek() {
				w.first(tile)
			}
			preview := func() *palette {
				isDark := dark() || alwaysDark(t.id)
				if t.appearance != "" {
					isDark = t.appearance == "dark"
				}
				return paletteFor(t.id, isDark)
			}
			mascot := themeMascotOf(t.id)
			tile.Children(func() {
				ui.Box().Key("frame").Style(style.Width(themeTileW), style.Height(themeTileH), style.NoShrink(true)).Children(func() {
					swatch := ui.Box().Key("swatch").Style(style.Width(themeTileW), style.Height(themeTileH), style.Radius(8), style.Overflow(style.Clip), style.BorderWidth(1),
						style.Background(func() style.Color { return preview().editor }), style.BorderColor(func() style.Color { return preview().border }),
						style.Hover(style.BorderColor(p.muted.Alpha(0.6))), hoverFade)
					swatch.Draw(func(pt *ui.Painter, r ui.Rect) {
						paintSwatch(pt, r, preview(), mascot, themeTileH/float32(swatchH), false)
					})
					ui.Effect(func() { preview(); swatch.Repaint() })
					ui.Show(on, func() { w.chosenMarks(tile, 8, themeRing{}) })
				})
				ui.Text(t.name()).Key("name").Style(style.FontSize(12), style.FontWeight(func() style.Weight {
					if on() {
						return 600
					}
					return 400
				}), style.TextColor(func() style.Color {
					w.changes()
					if on() {
						return p.text
					}
					return p.muted
				}), style.SingleLine(true), style.MaxWidth(themeTileW))
			})
		}
	})
}

// chosenMarks draws the ring and check of a selected settings tile.
func (w *prefsWindow) chosenMarks(tile ui.Element, radius float32, match any) {
	p := w.pal
	ui.Box().Key("ring").Style(style.Position(style.Absolute), style.Left(-4), style.Top(-4), style.Right(-4), style.Bottom(-4),
		style.Radius(radius+3), style.BorderWidth(2), style.BorderColor(p.accent), style.Shadow(func() style.BoxShadow {
			if tile.FocusVisible() {
				return style.BoxShadow{Spread: 3, Color: p.accent.Alpha(0.25)}
			}
			return style.BoxShadow{}
		}), ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: motionMove, Ease: ui.EaseInOut}, Match: match}))
	ui.Box().Key("check").Style(style.Position(style.Absolute), style.Top(-7), style.Right(-7), style.Radius(9), style.Background(p.fill), style.BorderWidth(2), style.BorderColor(p.editor), style.Justify(style.Center), style.Align(style.Center),
		style.Width(18), style.Height(18), dotPop).Children(func() {
		ui.Icon(iconCheck()).Style(style.FontSize(10), style.TextColor(p.fillText))
	})
}

// The size of an app icon's tile in the settings window, and of the icon
// in it.
const appIconTileW, appIconSize = 96, 64

type appIconRing struct{}

func (w *prefsWindow) appIconTiles(chosen string, apply func(any)) {
	p := w.pal
	f, _ := settings.FieldOf("appIcon")
	selected := prefSignal(func() int {
		w.changes()
		id := w.m.s.AppIcon
		if id == "" {
			id = chosen
		}
		return max(slices.Index(f.Options, appIconID(id)), 0)
	}, func(a, b int) bool { return a == b }, func(i int) {
		if i >= 0 && i < len(f.Options) {
			apply(f.Options[i])
		}
	})
	tiles := ui.SegmentedBase(selected)
	tiles.Group.Key("prefs-app-icons").Style(style.Wrap(true), style.Gap(10)).Label(prefTitle("appIcon")).Children(func() {
		for i, id := range f.Options {
			name := prefOption("appIcon", id)
			on := func() bool { return i == selected.Get() }
			tile := tiles.Segment().Style(style.Direction(style.Vertical), style.Width(appIconTileW), style.Gap(7), style.Align(style.Center),
				style.Hover(style.Y(-2)), style.Pressed(style.Scale(0.97)), ui.Animate(&ui.Transition{Animation: ui.Snappy, Pose: true})).
				Label(name).FocusRing(false)
			if i == selected.Peek() {
				w.first(tile)
			}
			tile.Children(func() {
				ui.Box().Key("frame").Style(style.Width(appIconTileW), style.Height(appIconTileW), style.NoShrink(true)).Children(func() {
					ui.Box().Key("card").Style(style.Width(appIconTileW), style.Height(appIconTileW), style.Radius(12), style.Background(p.text.Alpha(0.04)),
						style.BorderWidth(1), style.BorderColor(p.border), style.Hover(style.BorderColor(p.muted.Alpha(0.6))), style.Justify(style.Center),
						style.Align(style.Center), hoverFade).Children(func() {
						if bitmap := appIconBitmaps()[id]; bitmap != nil {
							ui.Image(bitmap).Key("icon").Style(style.Width(appIconSize), style.Height(appIconSize))
						}
					})
					ui.Show(on, func() { w.chosenMarks(tile, 12, appIconRing{}) })
				})
				ui.Text(name).Key("name").Style(style.FontSize(12), style.FontWeight(func() style.Weight {
					if on() {
						return 600
					}
					return 400
				}), style.TextColor(func() style.Color {
					w.changes()
					if on() {
						return p.text
					}
					return p.muted
				}), style.SingleLine(true), style.MaxWidth(appIconTileW))
			})
		}
	})
}

// toggle animates its knob, hover, and press independently.
func (w *prefsWindow) toggle(on *ui.Signal[bool]) ui.Element {
	c, p := ui.Current(), w.pal
	t := c.Theme()
	hover, held := ui.NewSignal(false), ui.NewSignal(false)
	sw := ui.SwitchBase(on).Style(style.Width(t.Space(9)), style.Height(t.Space(5)), style.Radius(t.Space(2.5))).OnHover(hover.Set).OnPress(held.Set)
	pos := ui.AnimateTo(func() float32 { return unit(on.Get()) }, ui.Animation{Duration: motionShow})
	hot := ui.AnimateTo(func() float32 { return unit(hover.Get()) }, ui.Animation{Duration: motionHover})
	hold := ui.AnimateTo(func() float32 { return unit(held.Get()) }, ui.Animation{Duration: motionTap})
	sw.Style(style.Background(func() style.Color {
		w.changes()
		off := p.text.Alpha(0.16).Mix(p.text.Alpha(0.26), hot.Get())
		lit := p.fill.Mix(p.fillHover, hot.Get())
		return off.Mix(lit, pos.Get())
	}))
	ui.Effect(func() { pos.Get(); hold.Get(); sw.Repaint() })
	sw.Draw(func(pt *ui.Painter, r ui.Rect) {
		in := t.Space(0.5)
		d := r.H - 2*in
		kw := d * (1 + 0.2*hold.Peek())
		at := pos.Peek()
		if c.Direction() == ui.RightToLeft {
			at = 1 - at
		}
		knob := ui.Rect{X: r.X + in + at*(r.W-2*in-kw), Y: r.Y + in, W: kw, H: d}
		pt.Shadow(knob, d/2, 0, 1, 3, 0, style.RGBA(0, 0, 0, 0.25))
		pt.Fill(knob, style.RGB(255, 255, 255), d/2)
	})
	return sw
}

type segmentThumb struct{ key string }

func (w *prefsWindow) segmented(key string, selected *ui.Signal[int], labels []string, label string, disabled func() bool) {
	p := w.pal
	if disabled == nil {
		disabled = func() bool { return false }
	}
	parts := ui.SegmentedBase(selected)
	parts.Group.Key(key).Style(style.Align(style.Stretch), style.Padding(2), style.Gap(2), style.Radius(7),
		style.Background(p.text.Alpha(0.05)), style.BorderWidth(1), style.BorderColor(p.border)).Label(label).Children(func() {
		for i, text := range labels {
			on := func() bool { return i == selected.Get() }
			hover := ui.NewSignal(false)
			segment := parts.Segment().Style(style.Padding(3, 12), style.Radius(5), hoverFade, style.Hover(style.Background(p.hover))).
				Label(text).Disabled(disabled).OnHover(hover.Set)
			if i == selected.Peek() {
				w.first(segment)
			}
			segment.Children(func() {
				ui.Show(on, func() {
					bg := style.Palette.Surface
					shadow := style.RGBA(20, 20, 40, 0.12)
					if p.dark {
						bg, shadow = style.Palette.SurfacePressed, style.RGBA(0, 0, 0, 0.3)
					}
					ui.Box().Key("thumb").Style(style.Position(style.Absolute), style.Left(0), style.Top(0), style.Right(0), style.Bottom(0),
						style.Radius(5), style.BorderWidth(1), style.BorderColor(p.border), style.Background(bg),
						style.Shadow(style.BoxShadow{Y: 1, Blur: 2, Color: shadow}),
						ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: motionMove, Ease: ui.EaseInOut}, Match: segmentThumb{key}}))
				})
				ui.Text(text).Style(style.FontSize(12), style.FontWeight(500), style.SingleLine(true), style.Opacity(0))
				ui.Row().Key("label").Style(style.Position(style.Absolute), style.Left(0), style.Top(0), style.Right(0), style.Bottom(0),
					style.Justify(style.Center), style.Align(style.Center)).Children(func() {
					ui.Text(text).Style(style.FontSize(12), style.FontWeight(500), style.TextColor(func() style.Color {
						w.changes()
						col := p.muted
						if on() || hover.Get() {
							col = p.text
						}
						if disabled() {
							col = col.Alpha(0.5)
						}
						return col
					}), style.SingleLine(true))
				})
			})
		}
	})
}

// segmentedFits reports whether the options of a preference fit in a
// switch of them, rather than a menu: a few, of short names.
func segmentedFits(labels []string) bool {
	n := 0
	for _, l := range labels {
		n += utf8.RuneCountInString(l)
	}
	return len(labels) <= 3 && n <= 28
}

// prefSliders are the numbers the window sets with a slider, which shows
// the value as it moves: those whose range a slider spans well.
var prefSliders = map[string]bool{"zoomLevel": true, "fontSize": true, "fontWeight": true, "lineHeight": true}

// sliderControl sets a number of the preferences with a slider, its
// value beside it and a stepper for a step at a time. Dragging changes
// only what the window shows, the code of the fonts too: the value
// applies as the slider is let go, so the windows lay out once.
func (w *prefsWindow) sliderControl(f settings.Field, read func() float64, apply func(any)) {
	p := w.pal
	buf := w.numbers[f.Key]
	if buf == nil {
		buf = new(float64)
		w.numbers[f.Key] = buf
	}
	value := ui.NewSignal(read())
	ui.Watch(read, func(number, _ float64) {
		if w.held != f.Key {
			value.Set(number)
		}
	})
	ui.Watch(value.Get, func(number, _ float64) {
		*buf = number
		if w.held == f.Key {
			w.changed()
		} else if number != read() {
			apply(number)
		}
	})
	ui.Row().Key("prefs-slider-"+f.Key).Style(style.Gap(10), style.Align(style.Center)).Children(func() {
		slider := w.first(ui.StepSlider(value, f.Min, f.Max, f.Step).Key("slider").Style(style.Width(168)).Label(prefTitle(f.Key)))
		slider.OnPress(func(held bool) {
			if held {
				w.held = f.Key
				return
			}
			if w.held == f.Key {
				w.held = ""
				if number := value.Peek(); number != read() {
					apply(number)
				}
				w.changed()
			}
		})
		ui.Text(func() string { return prefNumber(f.Key, value.Get()) }).Key("value").Style(style.FontSize(12), style.FontWeight(500),
			style.FontFeatures("tnum"), style.TextColor(p.text), style.Width(54), style.TextAlign(style.End), style.SingleLine(true)).
			ContentTransition(ui.ContentTransition{Numeric: true})
		ui.Stepper(value, f.Min, f.Max, f.Step).Key("stepper").Label(prefTitle(f.Key))
	})
}

// liveNumber is a number of the preferences as the window shows it: as
// its slider is, while it is dragged.
func (w *prefsWindow) liveNumber(key string, v float64) float64 {
	if w.held == key && w.numbers[key] != nil {
		return *w.numbers[key]
	}
	return v
}

// prefNumber is how the value of a number of the preferences reads
// beside its slider.
func prefNumber(key string, v float64) string {
	switch key {
	case "zoomLevel":
		return fmt.Sprintf("%.0f%%", 100*math.Pow(1.2, v))
	case "fontSize":
		return strconv.FormatFloat(v, 'f', -1, 64) + " pt"
	case "lineHeight":
		return strconv.FormatFloat(v, 'f', 2, 64)
	}
	return strconv.FormatFloat(v, 'f', -1, 64)
}

// prefFonts are the text preferences set by the font picker.
var prefFonts = map[string]bool{"fontFamily": true, "terminalFontFamily": true}

// fontFamilies lists the available font families once, off the UI thread.
func (w *prefsWindow) fontFamilies(current string) []string {
	if !w.familiesAsked && w.win != nil {
		w.familiesAsked = true
		win := w.win
		go func() {
			names := visibleFontNames(ui.FontFamilies())
			win.Update(func() { w.families = names; w.changed() })
		}()
	}
	if !w.monospacedFontsOnly {
		return w.families.all
	}
	// Keep the installed family already in use among the choices.
	mono := w.families.monospaced
	current = strings.TrimSpace(current)
	nonMono := w.families.all[len(mono):]
	if i := slices.IndexFunc(nonMono, func(name string) bool { return strings.EqualFold(name, current) }); i >= 0 {
		return append(slices.Clone(mono), nonMono[i])
	}
	return mono
}

type fontFamilyNames struct {
	all, monospaced []string
}

// visibleFontNames puts known monospaced families first. Some coding
// fonts lack the system's monospace trait, so every visible family is offered.
func visibleFontNames(families []ui.FontFamily) fontFamilyNames {
	var mono, other []string
	for _, f := range families {
		if strings.HasPrefix(f.Name, ".") {
			continue
		}
		if f.Monospaced {
			mono = append(mono, f.Name)
		} else {
			other = append(other, f.Name)
		}
	}
	return fontFamilyNames{all: append(mono, other...), monospaced: mono}
}

// fontOptions are the families the picker of the fonts offers for what
// is typed in it, "" for all: the system's monospaced font first, then
// those that start with it, then those that have it.
func fontOptions(families []string, typed string) []string {
	all := append([]string{"monospace"}, families...)
	q := strings.ToLower(strings.TrimSpace(typed))
	if q == "" {
		return all
	}
	var starts, has []string
	for _, f := range all {
		switch l := strings.ToLower(f); {
		case strings.HasPrefix(l, q):
			starts = append(starts, f)
		case strings.Contains(l, q):
			has = append(has, f)
		}
	}
	return append(starts, has...)
}

const (
	fontPickerWidth = 240
	fontRowHeight   = 28
	fontVisibleRows = 9
)

// fontPicker previews the family chosen by the arrows or pointer while the
// field keeps its text and focus.
func (w *prefsWindow) fontPicker(f settings.Field, read func() string, apply func(any)) {
	p := w.pal
	text := ui.NewSignal(read())
	open, filtering := ui.NewSignal(false), ui.NewSignal(false)
	highlight := ui.NewSignal("")
	names := ui.NewMemoFunc(func() []string {
		w.changes()
		query := ""
		if filtering.Get() {
			query = text.Get()
		}
		return fontOptions(w.fontFamilies(read()), query)
	}, slices.Equal)
	field := ui.Box().Key("prefs-control-" + f.Key).Style(style.Width(fontPickerWidth))
	var input, filter ui.Element
	var list *ui.ListElement[string, string]
	choose := func(name string) {
		if f.Key == "fontFamily" && strings.TrimSpace(name) == "" {
			return
		}
		if name != read() {
			apply(name)
		}
		text.Set(name)
		open.Set(false)
		input.Focus()
	}
	begin := func() {
		if !open.Peek() {
			open.Set(true)
			filtering.Set(false)
			highlight.Set("")
		}
	}
	field.Children(func() {
		in := ui.TextInputBase(text)
		if ph := prefText("prefHint", f.Key); ph != prefKey("prefHint", f.Key) {
			in.Placeholder(ph)
		}
		input = w.first(in.Element.Key("font").Role(ui.RoleComboBox).Style(style.Height(30), style.Padding(0, 30, 0, 10),
			style.Radius(6), style.Background(style.Palette.Surface), style.BorderWidth(1), style.BorderColor(p.border),
			style.Font(func() string { return monoFallback(read()) }), style.FontSize(12.5), style.TextColor(p.text), fieldFocus).
			Label(prefTitle(f.Key)).Expanded(open)).
			OnClick(begin)
		commit := w.trackDraft(f.Key, input, text, read, func(value any) {
			name := value.(string)
			if f.Key != "fontFamily" || strings.TrimSpace(name) != "" {
				apply(name)
			}
		}, open.Peek)
		in.OnSubmit(func() {
			if name := highlight.Peek(); open.Peek() && name != "" {
				choose(name)
			} else {
				commit()
				open.Set(false)
			}
		})
		input.OnKey(func(k ui.KeyEvent) bool {
			if k.Mods != 0 {
				return false
			}
			switch k.Key {
			case ui.KeyDown, ui.KeyUp:
				begin()
				shown := names.Get()
				if len(shown) == 0 {
					return true
				}
				i := slices.Index(shown, highlight.Peek())
				if k.Key == ui.KeyDown {
					i = min(i+1, len(shown)-1)
				} else if i < 0 {
					i = len(shown) - 1
				} else {
					i = max(i-1, 0)
				}
				highlight.Set(shown[i])
				if list != nil {
					list.ScrollTo(i, 0)
				}
				return true
			case ui.KeyEscape:
				if open.Peek() {
					open.Set(false)
					return true
				}
			case ui.KeyTab:
				if open.Peek() && filter.Valid() {
					filter.Focus()
					return true
				}
			}
			return false
		})
		ui.Watch(text.Get, func(value, _ string) {
			if !input.Focused() || value == read() {
				return
			}
			begin()
			filtering.Set(true)
			shown := names.Get()
			name := ""
			if len(shown) > 0 {
				name = shown[0]
			}
			highlight.Set(name)
			if list != nil {
				list.ScrollTo(0, style.Start)
			}
		})
		ui.Watch(open.Get, func(shown, _ bool) {
			if !shown && !input.Focused() {
				commit()
			}
		})
		arrow := ui.ButtonBase().Key("arrow").Style(style.Position(style.Absolute), style.Right(4), style.Top(4),
			style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.Width(22), style.Height(22),
			style.Hover(style.Background(p.hover)), hoverFade).Label(locales.PrefsFontsShow()).KeepFocus()
		arrow.OnClick(func() {
			if open.Peek() {
				open.Set(false)
			} else {
				begin()
			}
			input.Focus()
		})
		turn := ui.AnimateTo(func() float32 { return 180 * unit(open.Get()) }, ui.Snappy)
		arrow.Children(func() {
			ui.Icon(iconChevronDown()).Key("chevron").Style(style.FontSize(12), style.TextColor(p.muted), style.Rotate(turn.Get))
		})
	})
	ui.PopoverBase(field, open, func(panel ui.Element) {
		shadow := style.BoxShadow{Y: 8, Blur: 24, Color: style.RGBA(20, 20, 40, 0.16)}
		if p.dark {
			shadow = style.BoxShadow{Y: 10, Blur: 28, Color: style.RGBA(0, 0, 0, 0.42)}
		}
		panel.Key("font-popup-"+f.Key).Style(style.Width(fontPickerWidth), style.Padding(4), style.Radius(8),
			style.Background(style.Palette.Surface), style.BorderWidth(1), style.BorderColor(p.border), style.Shadow(shadow)).KeepFocus()
		mono := prefSignal(func() bool { w.changes(); return w.monospacedFontsOnly }, func(a, b bool) bool { return a == b },
			func(on bool) { w.monospacedFontsOnly = on; highlight.Set(""); w.changed() })
		label := locales.PrefsFontsMonospacedOnly()
		filter = ui.Checkbox(mono, label).Key("font-filter").Label(label).Style(style.Height(fontRowHeight), style.Padding(0, 8), style.Align(style.Center)).
			OnShortcut(ui.Shift, ui.KeyTab, func() { input.Focus() })
		ui.Show(func() bool { return len(names.Get()) == 0 }, func() {
			ui.Text(locales.PrefsFontsNoMatches()).Style(style.Padding(6, 8), style.FontSize(13), style.TextColor(p.muted))
		})
		list = ui.List(names, func(name string) string { return name }, func(name string, lr ui.ListRow) {
			item := ui.Row().Style(style.Height(fontRowHeight), style.Padding(0, 8), style.Gap(8), style.Radius(5), style.Align(style.Center), hoverFade).
				Role(ui.RoleListItem).Label(name).Tooltip(name).OnClick(func() { choose(name) })
			item.OnPointerMove(func(_, _ float32) { highlight.Set(name) })
			checked := func() bool { return strings.EqualFold(strings.TrimSpace(read()), name) }
			item.Checked(checked)
			ui.Watch(lr.Selected, func(selected, _ bool) {
				if selected {
					input.ActiveDescendant(item)
				}
			})
			item.Children(func() {
				ui.Text(name).Style(style.Font(monoFallback(name)), style.FontSize(13), style.TextColor(p.text), style.SingleLine(true), style.Grow(1), style.Shrink(1), style.MinWidth(0))
				ui.Show(checked, func() {
					ui.Icon(iconCheck()).Style(style.FontSize(12), style.TextColor(p.accent), style.NoShrink(true))
				})
			})
		}).Select(highlight).KeepFocus().RowHeight(fontRowHeight).OnActivate(choose).
			Style(style.Height(func() float32 { return fontRowHeight * float32(min(len(names.Get()), fontVisibleRows)) }))
		list.Element.Key("fonts")
		list.SelectionColor(p.active).SelectionTextColor(p.text)
		ui.OnCleanup(func() { list = nil })
	})
	if f.Key == "fontFamily" {
		ui.Watch(func() string {
			if open.Get() {
				return highlight.Get()
			}
			return ""
		}, func(peek, _ string) {
			if w.peek != peek {
				w.peek = peek
				w.changed()
			}
		})
		ui.OnCleanup(func() {
			if w.peek != "" {
				w.peek = ""
				w.changed()
			}
		})
	}
}

// previewCode is the code the fonts show in, with the pairs that coding
// fonts join and the glyphs they tell apart.
const previewCode = `// The quick brown fox jumps over the lazy dog
func greet(name string) (string, error) {
    if name != "" && len(name) <= 0x20 {
        return "Hello, " + name + "!", nil
    }
    return "", errors.New("-> no name => 0O 1lI")
}
`

// previewLines is the code of the preview, lexed once.
var previewLines = sync.OnceValue(func() []highlight.Line {
	return highlight.Lex(highlight.Lexer("preview.go"), strings.TrimSuffix(previewCode, "\n"))
})

// previewCaret is the line of the preview the caret is on.
const previewCaret = 2

// fontPreview shows code as the editor would in the fonts chosen: their
// family, size, weight, line height and features, as their sliders and
// fields are while they change.
func (w *prefsWindow) fontPreview() {
	type fontLook struct {
		name, features     string
		size, line, height float32
		weight             int
	}
	ui.DynamicOn(func() fontLook {
		w.changes()
		s := w.m.s.Prefs
		name := s.FontFamily
		if w.peek != "" {
			name = w.peek
		}
		return fontLook{name, strings.Join(s.FontFeatures, ","),
			float32(w.liveNumber("fontSize", float64(s.FontSize))),
			float32(w.liveNumber("lineHeight", float64(s.LineHeight))),
			float32(int(s.FontSize*s.LineHeight + 0.5)),
			int(w.liveNumber("fontWeight", float64(s.FontWeight)))}
	}, func(k fontLook) { w.fontPreviewContent(k.name, k.features, k.size, k.line, k.height, k.weight) })
}

func (w *prefsWindow) fontPreviewContent(name, features string, size, lh, appliedHeight float32, weight int) {
	p := w.pal
	family := monoFallback(name)
	lineH := float32(int(size*lh + 0.5))
	lines := previewLines()
	// As high as the code in the fonts applied, which a slider dragged
	// leaves be, rather than move the slider away from the pointer: the
	// preview takes its new height as it is let go.
	height := 20 + float32(len(lines))*appliedHeight
	ui.Column().Key("prefs-preview").Style(style.Radius(10), style.Overflow(style.Clip), style.Background(p.editor), style.BorderWidth(1), style.BorderColor(p.border), ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: motionShow, Ease: ui.EaseOut}, Size: true})).Children(func() {
		ui.Row().Key("bar").Style(style.Height(30), style.Padding(0, 12), style.Gap(7), style.Align(style.Center), style.Background(p.chrome), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(func() {
			ui.Icon(iconFileCode()).Style(style.FontSize(12), style.TextColor(p.muted), style.NoShrink(true))
			ui.Text("greet.go").Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true))
			ui.Spacer()
			ui.Textf("%s · %s · %d · %s", strings.TrimSpace(name), prefNumber("fontSize", float64(size)),
				weight, prefNumber("lineHeight", float64(lh))).Key("about").
				Style(style.Font(family), style.FontSize(11), style.FontFeatures("tnum"), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
		})
		gutterW := size * 2.2
		ui.Column().Key("code").Style(style.Padding(10, 0), style.Height(height), style.Overflow(style.Clip)).Children(func() {
			for i, line := range lines {
				row := ui.Row().Key(i).Style(style.Height(lineH), style.Align(style.Center))
				if i == previewCaret {
					row.Style(style.Background(p.line))
				}
				row.Children(func() {
					num := p.gutter
					if i == previewCaret {
						num = p.gutterNow
					}
					ui.Text(strconv.Itoa(i+1)).Style(style.Font(family), style.FontSize(size), style.FontWeight(style.Weight(weight)), style.FontFeatures("tnum"), style.TextColor(num), style.Width(gutterW), style.Padding(0, size*0.9, 0, 0), style.TextAlign(style.End), style.SingleLine(true), style.NoShrink(true))
					ui.Spans(previewSpans(line, p, family, size, weight, features)).Style(style.FixedLineHeight(lineH), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
					if i == previewCaret {
						ui.Box().Key("caret").Style(style.Width(2), style.Height(size*1.25), style.Radius(1), style.Background(p.accent), style.NoShrink(true))
					}
				})
			}
		})
	})
}

// previewSpans are a line of the preview in the colors of its syntax.
func previewSpans(line highlight.Line, p *palette, family string, size float32, weight int, features string) []ui.Span {
	runes := []rune(line.Text)
	var out []ui.Span
	add := func(from, to int, col style.Color) {
		if from < to {
			out = append(out, ui.Span{Text: string(runes[from:to]), Style: style.Of(style.Font(family), style.FontSize(size), style.FontWeight(style.Weight(weight)), style.FontFeatures(features), style.TextColor(col))})
		}
	}
	at := 0
	for _, t := range line.Tokens {
		add(at, min(t.Start, len(runes)), p.text)
		col := p.syntax[t.Kind]
		if col == (style.Color{}) {
			col = p.text
		}
		add(min(t.Start, len(runes)), min(t.End, len(runes)), col)
		at = min(t.End, len(runes))
	}
	add(at, len(runes), p.text)
	return out
}

// toastMotion is how a toast of the window comes and goes: it slides up
// as it fades in, and fades out as it sinks back.
var toastMotion = style.Of(style.Enter(style.Y(16)), style.Exit(style.Y(8)),
	ui.Animate(&ui.Transition{Colors: true, Animation: ui.Animation{Duration: motionMove, Ease: ui.EaseOut}}))

func (w *prefsWindow) toasts() {
	p := w.pal
	ui.ToastViewportBase(func(viewport ui.Element) {
		viewport.Style(style.Padding(0, 16, 22, prefsSidebarW+16), style.Align(style.Center), style.Gap(8))
	}, func(t ui.ToastParts) {
		shadow := style.BoxShadow{Y: 8, Blur: 24, Color: style.RGBA(20, 20, 40, 0.16)}
		if p.dark {
			shadow = style.BoxShadow{Y: 10, Blur: 28, Color: style.RGBA(0, 0, 0, 0.42)}
		}
		t.Root.Style(style.Direction(style.Horizontal), style.Gap(10), style.Padding(6, 6, 6, 12), style.Radius(9), style.Align(style.Center),
			style.MaxWidth(520), style.Background(style.Palette.Surface), style.BorderWidth(1), style.BorderColor(p.border), style.Shadow(shadow), toastMotion)
		icon, col := iconUndo(), p.accent
		if t.Type == "error" {
			icon, col = iconTriangleAlert(), p.dangerFg
		}
		ui.Icon(icon).Style(style.FontSize(13), style.TextColor(col), style.NoShrink(true))
		ui.Text(t.Title).Style(style.FontSize(12.5), style.TextColor(p.text), style.Shrink(1), style.MinWidth(0), style.Padding(4, 0))
		if t.Action != "" {
			b := t.ActionButton().Style(style.Padding(4, 10), style.Radius(6), style.NoShrink(true),
				style.Hover(style.Background(p.accent.Alpha(0.14))), hoverFade)
			pressPose(b)
			b.Children(func() {
				ui.Text(t.Action).Style(style.FontSize(12.5), style.FontWeight(600), style.TextColor(p.accent), style.SingleLine(true))
			})
		}
		t.CloseButton().Style(style.Width(24), style.Height(24), style.Radius(6), style.Align(style.Center), style.Justify(style.Center),
			style.NoShrink(true), style.Hover(style.Background(p.hover)), hoverFade).Label(locales.PrefsDismiss()).Children(func() {
			ui.Icon(iconX()).Style(style.FontSize(11), style.TextColor(p.faint))
		})
	})
}

// undoable shows a toast of what was just done, with Undo, which runs
// undo.
func (w *prefsWindow) undoable(id, message string, undo func()) {
	w.notes = append(w.notes, ui.Toast{ID: id, Title: message, Timeout: 6 * time.Second, Action: locales.ButtonUndo(), OnAction: undo})
	w.invalidate()
}
