package main

import (
	"context"
	"encoding/json"
	"fmt"
	"maps"
	"math"
	"os"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/keymap"
	"lidelle/internal/plugin"
	"lidelle/internal/settings"
	"lidelle/locales"
)

// pluginsPage is what the Plugins page of the settings window keeps: what
// is typed to install, the index as last read, the plugins as last
// listed, and the work going on.
type pluginsPage struct {
	source string
	// busy says what is being done, "" for nothing, and target is the
	// plugin it is done to, whose row shows it: "" for one typed in.
	busy, target string
	// err is what the last install, update or removal failed with, which
	// the row of errFor shows, or the install card for "".
	err, errFor string
	// confirm is the plugin whose removal waits for a second click.
	confirm string

	index    []indexItem
	indexOK  bool
	reading  bool
	indexErr string
	filter   string
	// shown are the entries of the index that match shownFor, the filter
	// they were found for.
	shown    []int
	shownFor string

	// items are the plugins as the change gen of them listed them, and
	// installed their names, which the index marks.
	items     []pluginItem
	installed map[string]bool
	gen       uint64
	listed    bool

	// detail is the plugin whose details show in place of the list, ""
	// for the list, and info what they show of it. back is set as the
	// list comes back from them, which slides it in from where they were;
	// listScroll keeps where the list was scrolled to meanwhile.
	detail     string
	info       pluginInfo
	back       bool
	listScroll *ui.ScrollState
}

// pluginItem is an installed plugin as its row shows it: what is told of
// it beside its manifest, worked out as the plugins change, not as each
// frame draws.
type pluginItem struct {
	*plugin.Plugin
	initial, source string
	fromGit         bool
}

// indexItem is an entry of the index as its row shows it, and what the
// filter looks in, lowercased once.
type indexItem struct {
	plugin.IndexEntry
	title, initial, source, hay string
}

// pluginItems are the plugins installed, listed anew once they changed.
func (w *prefsWindow) pluginItems() []pluginItem {
	pg := &w.plugins
	plugins.mu.Lock()
	gen := plugins.gen
	plugins.mu.Unlock()
	if pg.listed && pg.gen == gen {
		return pg.items
	}
	list := plugins.reg.Plugins()
	pg.items, pg.installed = make([]pluginItem, len(list)), make(map[string]bool, len(list))
	for i, pl := range list {
		o := plugins.reg.Origin(pl.Name)
		it := pluginItem{Plugin: pl, initial: initial(pl.Title()), fromGit: o.FromGit}
		switch {
		case pl.Bundled:
			it.source = locales.PluginsBundled()
		case pl.Script:
			it.source = locales.PluginScripts()
		case o.FromGit:
			it.source = repoName(o.URL)
		case o.Linked:
			it.source = locales.PluginsDev()
		default:
			it.source = locales.PluginsLocal()
		}
		pg.items[i] = it
		pg.installed[pl.Name] = true
	}
	pg.gen, pg.listed = gen, true
	return pg.items
}

// initial is the first letter of a name, as its tile shows it.
func initial(name string) string {
	for _, r := range name {
		return strings.ToUpper(string(r))
	}
	return "?"
}

// repoName is a Git URL as short as it reads: owner/repo of GitHub.
func repoName(url string) string {
	url = strings.TrimSuffix(strings.TrimPrefix(url, "https://"), ".git")
	return strings.TrimPrefix(url, "github.com/")
}

// pluginRowMotion is how a row of a plugin comes and goes, as one is
// installed or removed: it opens and closes rather than jumps.
var pluginRowMotion = style.Of(ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Size: true, Colors: true}),
	style.Enter(style.Height(0), style.Opacity(0)), style.Exit(style.Height(0), style.Opacity(0)))

type pluginActivity struct {
	busy, target, err, errFor, confirm string
}

func (w *prefsWindow) pluginActivity() pluginActivity {
	w.changes()
	pg := &w.plugins
	return pluginActivity{pg.busy, pg.target, pg.err, pg.errFor, pg.confirm}
}

// pluginsPane is the Plugins page: the plugins installed, bundled and
// scripts, each with its switch and the way to its details; the
// shortcuts plugins could not take; and installing from the index or Git.
func (w *prefsWindow) pluginsPane() {
	ui.DynamicOn(func() *plugin.Plugin {
		w.changes()
		if w.plugins.detail != "" && plugins != nil {
			for _, it := range w.pluginItems() {
				if it.Name == w.plugins.detail {
					return it.Plugin
				}
			}
		}
		return nil
	}, func(selected *plugin.Plugin) {
		if selected == nil {
			w.pluginsList()
			return
		}
		for i, it := range w.plugins.items {
			if it.Plugin == selected {
				w.pluginDetail(&w.plugins.items[i])
				return
			}
		}
	})
}

func (w *prefsWindow) pluginsList() {
	p := w.pal
	pg := &w.plugins
	if pg.listScroll == nil {
		pg.listScroll = ui.NewScrollState()
	}
	w.head("prefs-head", iconPlug(), prefSection(settings.CatPlugins), func() {
		ui.Button(locales.CmdPluginsReload()).Key("plugins-reload").Style(style.FontSize(12), style.Padding(3, 10)).OnClick(func() {
			if plugins != nil {
				go plugins.reloadAll()
			}
		})
		ui.Button(locales.CmdPluginsOpenFolder()).Key("plugins-folder").Style(style.FontSize(12), style.Padding(3, 10)).OnClick(func() {
			w.inFront(func(a *app) { a.openPluginsFolder() })
		})
	})
	ui.ScrollView().Key("prefs-rows-plugins").Style(style.Grow(1), style.MinHeight(0)).TrackScroll(pg.listScroll).Children(func() {
		page := ui.Column().Key("prefs-page-plugins").Style(style.Padding(20, 28, 32, 28), style.Gap(10), style.AlignSelf(style.Center), style.Width(style.Percent(
			100)), style.MaxWidth(prefsPageWidth))
		if pg.back {
			slideIn(page, -pageSlide)
		} else {
			fadePage(page)
		}
		page.OnShortcut(0, ui.KeyEscape, func() { w.toSidebar() })
		page.Children(func() {
			if plugins == nil {
				w.emptyState("plugins-none", iconPlug(), locales.PluginsNotStarted())
				return
			}
			if plugins.reg.Safe() {
				w.note("plugins-safe", iconTriangleAlert(), p.modifiedFg, locales.PluginsSafeMode(), nil)
			}
			ui.DynamicOn(func() uint64 {
				w.changes()
				w.pluginItems()
				return pg.gen
			}, func(uint64) {
				items := pg.items
				w.sectionLabel("plugins-installed-head", locales.PluginsInstalledMark(), len(items))
				w.card("plugins-list", func() {
					if len(items) == 0 {
						w.emptyState("plugins-none", iconPlug(), locales.PluginsNone())
					}
					for i := range items {
						ui.DynamicOn(w.pluginActivity, func(pluginActivity) { w.pluginRow(&items[i], i > 0) })
					}
				})
				if skipped := w.skippedPluginKeys(); len(skipped) > 0 {
					w.sectionLabel("plugins-keys-head", locales.PluginsSkippedKeys(), 0)
					w.card("plugins-keys", func() {
						for i, k := range skipped {
							w.skippedKeyRow(i, k)
						}
					})
				}
			})
			w.indexCard()
			w.installCard()
			w.sectionLabel("plugins-settings-head", locales.PluginsLidelleSettings(), 0)
			w.card("prefs-card-plugins", func() {
				first := true
				for _, f := range settings.Schema {
					if f.Category != settings.CatPlugins || f.Key == "plugins" || f.Memory {
						continue
					}
					if !first {
						ui.Row().Key("prefs-rule-"+f.Key).Style(style.Height(1), style.Margin(0, 16), style.Background(p.border), style.NoShrink(true))
					}
					first = false
					w.row(f, nil)
				}
			})
		})
	})
}

// sectionLabel is the label above a card of the Plugins page, with how
// many the card lists when n is more than 0.
func (w *prefsWindow) sectionLabel(key, text string, n int) {
	p := w.pal
	ui.Row().Key(key).Style(style.Padding(10, 4, 0, 4), style.Gap(6), style.Align(style.Center)).Children(func() {
		ui.Text(strings.ToUpper(text)).Style(style.FontSize(10.5), style.FontWeight(600), style.LetterSpacing(0.7), style.TextColor(p.faint), style.SingleLine(true))
		if n > 0 {
			ui.Text(strconv.Itoa(n)).Key("count").Style(style.FontSize(10), style.FontWeight(600), style.TextColor(p.muted), style.Padding(0, 6), style.Radius(8), style.MinWidth(18), style.TextAlign(style.Center), style.Background(p.text.Alpha(0.07))).ContentTransition(ui.ContentTransition{Numeric: true})
		}
	})
}

// emptyState says a card has nothing to list, under a badge of icon.
func (w *prefsWindow) emptyState(key string, icon *ui.SVG, text string) {
	p := w.pal
	ui.Column().Key(key).Style(style.Padding(28, 24), style.Gap(10), style.Align(style.Center)).Children(func() {
		popUp(ui.Box().Key("badge").Style(style.Width(40), style.Height(40)).Style(style.Radius(20), style.Background(p.text.Alpha(0.06)), style.Justify(style.Center), style.Align(style.Center))).Children(func() {
			ui.Icon(icon).Style(style.FontSize(17), style.TextColor(p.muted))
		})
		ui.Text(text).Style(style.FontSize(12.5), style.LineHeight(1.4), style.TextColor(p.muted), style.TextAlign(style.Center), style.MaxWidth(420))
	})
}

// note is a line that stands out of the page, in col, as a warning or an
// error does: the text can be chosen to copy, and dismiss, when set, is
// what its close button does.
func (w *prefsWindow) note(key string, icon *ui.SVG, col style.Color, text string, dismiss func()) ui.Element {
	p := w.pal
	return ui.Row().Key(key).Style(style.Padding(8, 8, 8, 12), style.Gap(9), style.Radius(8), style.Align(style.Start), style.Background(col.Alpha(0.08)), style.BorderWidth(1), style.BorderColor(col.Alpha(0.28))).Style(popIn).Children(func() {
		ui.Icon(icon).Style(style.FontSize(13), style.TextColor(col), style.NoShrink(true), style.Margin(2, 0, 0, 0))
		ui.Text(text).Style(style.FontSize(12), style.LineHeight(1.4), style.TextColor(p.text), style.Grow(1), style.Shrink(1), style.MinWidth(0), style.Margin(1, 0, 0, 0)).Selectable()
		if dismiss == nil {
			return
		}
		x := ui.ButtonBase().Key("dismiss").Style(style.Width(20), style.Height(20)).Style(style.Radius(5), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true)).
			Label(locales.PrefsDismiss()).Tooltip(locales.PrefsDismiss())
		x.Style(style.Hover(style.Background(col.Alpha(0.14))), hoverFade)
		pressPose(x)
		x.Children(func() {
			ui.Icon(iconX()).Style(style.FontSize(10.5), style.TextColor(p.muted))
		})
		x.OnClick(func() {
			dismiss()
		})
	})
}

// errNote shows what the work on the plugin of target failed with, if it
// did, with the button that dismisses it, indent in from the start.
func (w *prefsWindow) errNote(target string, indent float32) {
	pg := &w.plugins
	if pg.err == "" || pg.errFor != target {
		return
	}
	w.note("plugins-err", iconOctagonAlert(), w.pal.dangerFg, pg.err, func() {
		pg.err, pg.errFor = "", ""
		w.changed()
	}).Style(style.Margin(0, 0, 0, indent))
}

// busyLine shows what is being done to the plugin of target, if it is,
// indent in from the start.
func (w *prefsWindow) busyLine(target string, indent float32) {
	pg := &w.plugins
	if pg.busy == "" || pg.target != target {
		return
	}
	ui.Row().Key("plugins-busy").Style(style.Gap(8), style.Align(style.Center), style.Margin(0, 0, 0, indent)).Style(revealFade).Children(func() {
		ui.Spinner().Style(style.Width(11), style.Height(11))
		ui.Text(pg.busy).Style(style.FontSize(12), style.TextColor(w.pal.muted), style.SingleLine(true), style.Shrink(1))
	})
}

// tileIndent is how far the text of a row of a plugin starts from its
// tile's start, where what is under the text lines up.
const tileIndent = 34 + 12

// tile is the square of a plugin's initial at the start of its row, in
// the accent while it is on.
func (w *prefsWindow) tile(letter string, icon *ui.SVG, on bool) {
	w.tileOf(letter, icon, on, 34)
}

// tileOf is a plugin's tile of side size, its corners and letter in
// proportion.
func (w *prefsWindow) tileOf(letter string, icon *ui.SVG, on bool, size float32) {
	p := w.pal
	bg, fg := p.accent.Alpha(0.13), p.accent
	if !on {
		bg, fg = p.text.Alpha(0.06), p.muted
	}
	glyph := size * 0.44
	ui.Box().Key("tile").Style(style.Width(size), style.Height(size)).Style(style.Radius(size*0.265), style.NoShrink(true), style.Justify(style.Center), style.Align(style.Center), style.Background(bg)).Style(hoverFade).Children(func() {
		if icon != nil {
			ui.Icon(icon).Key("glyph").Style(style.FontSize(glyph), style.TextColor(fg)).Style(hoverFade)
		} else {
			ui.Text(letter).Key("glyph").Style(style.FontSize(glyph), style.FontWeight(600), style.TextColor(fg)).Style(hoverFade)
		}
	})
}

// pill is a short word beside a plugin's name, as its version, in col.
func (w *prefsWindow) pill(key, text string, col style.Color, mono bool) {
	t := ui.Text(text).Key(key).Style(style.FontSize(10.5), style.TextColor(col), style.Padding(0, 6), style.Radius(5), style.Background(col.Alpha(0.12)), style.SingleLine(true), style.NoShrink(true))
	if mono {
		t.Style(style.Font(w.monoFont()))
	} else {
		t.Style(style.FontWeight(600))
	}
}

// rowHover gives a row of a card the pointer's tint, and the rule above
// it, inset, unless it is the first.
func (w *prefsWindow) rowHover(row ui.Element, rule bool) {
	p := w.pal
	row.Style(style.Hover(style.Background(p.text.Alpha(0.035))))
	if rule {
		border := p.border
		row.Draw(func(pt *ui.Painter, r ui.Rect) {
			pt.Fill(ui.Rect{X: r.X + 16, Y: r.Y, W: r.W - 32, H: 1}, border, 0)
		})
	}
}

// iconButton is a small button of a row that shows only its icon, which
// tints with col under the pointer.
func (w *prefsWindow) iconButton(key string, icon *ui.SVG, label string, col style.Color, disabled bool) ui.Element {
	p := w.pal
	b := ui.ButtonBase().Key(key).Style(style.Width(26), style.Height(26)).Style(style.Radius(6), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true)).
		Label(label).Tooltip(label).Disabled(disabled)
	hover := ui.NewSignal(false)
	b.OnHover(hover.Set).Style(style.Hover(style.Background(col.Alpha(0.12))), hoverFade)
	pressPose(b)
	b.Children(func() {
		ui.Icon(icon).Key("icon").Style(style.FontSize(13), style.TextColor(func() style.Color {
			if disabled {
				return p.faint.Alpha(0.5)
			}
			if hover.Get() {
				return col
			}
			return p.muted
		}), hoverFade)
	})
	return b
}

// primaryButton is a button in the accent, of what a card is for, as
// Install: disabled, it lays its accent aside for a quiet face, rather
// than show it dimmed, which reads as all but enabled on a dark window.
func (w *prefsWindow) primaryButton(key, label string, disabled func() bool) ui.Element {
	p := w.pal
	b := ui.PrimaryButton(label).Key(key).Style(style.FontSize(12)).Disabled(disabled)
	b.Style(style.When(disabled, style.Background(p.text.Alpha(0.06)), style.TextColor(p.faint), style.BorderWidth(1), style.BorderColor(p.border)))
	return b.Style(hoverFade)
}

// dangerButton is a button that loses something, as a removal's confirm.
func (w *prefsWindow) dangerButton(key, label string) ui.Element {
	p := w.pal
	b := ui.PrimaryButton(label).Key(key).Style(style.FontSize(12), style.Padding(3, 10))
	return b.Style(style.Background(p.dangerFill), style.Hover(style.Background(p.dangerHover)),
		style.Pressed(style.Background(p.dangerPressed)), style.TextColor(p.dangerText), hoverFade)
}

// pluginState is what a plugin's row says of how it is doing, and the
// color of the dot before it.
func (w *prefsWindow) pluginState(st plugin.Stats) (string, style.Color) {
	return pluginStateOf(w.pal, st)
}

// pluginStateOf is how a plugin is doing, in words, and the color of its
// dot.
func pluginStateOf(p *palette, st plugin.Stats) (string, style.Color) {
	switch st.State {
	case plugin.StateOff:
		return locales.PluginsOff(), p.faint
	case plugin.StateCrashed:
		return locales.PluginsStopped(), p.dangerFg
	case plugin.StateRunning:
		return locales.PluginsRunning(st.ActivatedIn.Round(time.Millisecond).String()), p.addedFg
	case plugin.StateStatic:
		return locales.PluginsDeclares(), p.accent
	}
	// Starting, or waiting for its first call: in trouble when it has
	// failed, or cannot be read.
	if st.Err != "" {
		return locales.PluginsIdle(), p.dangerFg
	}
	return locales.PluginsIdle(), p.faint
}

// pluginRow is a plugin of the list: its tile, name, version and what it
// is; how it is doing and where it came from; its buttons and switch; and
// the way to its settings. rule draws the line above it.
func (w *prefsWindow) pluginRow(it *pluginItem, rule bool) {
	p := w.pal
	pg := &w.plugins
	pl := it.Plugin
	st := pl.Stats()
	on := !st.Disabled
	busy := pg.busy != ""
	row := ui.Column().Key("plugin-row-"+pl.Name).Style(style.Padding(14, 16), style.Gap(10)).Style(pluginRowMotion)
	w.rowHover(row, rule)
	hover := ui.NewSignal(false)
	row.OnHover(hover.Set)
	row.Children(func() {
		// The head of the row opens the plugin's details; its buttons and
		// switch take their own clicks.
		head := ui.Row().Key("head").Style(style.Gap(12), style.Align(style.Start)).Focusable().Label(locales.PluginsDetails(pl.Title()))
		head.OnClick(func() {
			w.openDetail(pl.Name)
		})
		head.Children(func() {
			var glyph *ui.SVG
			if pl.Script {
				glyph = iconFileCode()
			}
			w.tile(it.initial, glyph, on)
			ui.Column().Style(style.Gap(3), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
				ui.Row().Style(style.Gap(7), style.Align(style.Center)).Children(func() {
					title := p.text
					if !on {
						title = p.muted
					}
					ui.Text(pl.Title()).Key("title").Style(style.FontSize(13), style.FontWeight(600), style.TextColor(title), style.Shrink(1), style.SingleLine(true)).Style(hoverFade)
					if pl.Version != "" {
						w.pill("version", pl.Version, p.muted, true)
					}
					if it.fromGit && plugins.updateWaits(pl.Name) {
						w.pill("update-waits", locales.PluginsUpdateWaits(), p.accent, false)
					}
				})
				if pl.Description != "" {
					ui.Text(pl.Description).Style(style.FontSize(12), style.LineHeight(1.4), style.TextColor(p.muted))
				}
				state, dot := w.pluginState(st)
				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Padding(1, 0, 0, 0)).Children(func() {
					ui.Box().Key("dot").Style(style.Width(6), style.Height(6)).Style(style.Radius(3), style.NoShrink(true), style.Background(dot)).Style(hoverFade)
					ui.Text(state).Style(style.FontSize(11), style.TextColor(p.muted), style.SingleLine(true), style.NoShrink(true))
					ui.Text("·").Style(style.FontSize(11), style.TextColor(p.faint))
					ui.Text(pl.Name).Style(style.Font(w.monoFont()), style.FontSize(10.5), style.TextColor(p.faint), style.SingleLine(true), style.NoShrink(true))
					ui.Text("·").Style(style.FontSize(11), style.TextColor(p.faint))
					ui.Text(it.source).Style(style.FontSize(11), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
					if pl.Author != "" {
						ui.Text("·").Style(style.FontSize(11), style.TextColor(p.faint))
						ui.Text(locales.PluginsBy(pl.Author)).Style(style.FontSize(11), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
					}
				})
			})
			ui.Row().Style(style.Gap(6), style.Align(style.Center), style.NoShrink(true), style.MinHeight(34)).Children(func() {
				if it.fromGit && !pl.Bundled {
					ui.Button(locales.PluginsUpdate()).Key("update").Style(style.FontSize(12), style.Padding(3, 10)).Disabled(busy).OnClick(func() {
						w.updatePlugin(pl.Name)
					})
				}
				if !pl.Bundled && !pl.Script {
					w.iconButton("remove", iconTrash(), locales.PluginsRemove(), p.dangerFg, busy).OnClick(func() {
						pg.confirm = pl.Name
						w.changed()
					})
				}
				w.pluginToggle(pl, on).Label(pl.Title())
				// The way into the details, which leans toward them under
				// the pointer.
				ui.Icon(iconChevronRight()).Key("more").Style(style.FontSize(13), style.TextColor(p.faint), style.Margin(0, 0, 0, 2),
					style.When(hover.Get, style.TextColor(p.muted), style.X(2)), hoverFade)
			})
		})
		if st.Err != "" {
			w.note("plugin-err", iconOctagonAlert(), p.dangerFg, firstLine(st.Err), nil).Style(style.Margin(0, 0, 0, tileIndent))
		}
		w.busyLine(pl.Name, tileIndent)
		w.errNote(pl.Name, tileIndent)
		if pg.confirm == pl.Name {
			w.confirmRemove(pl, tileIndent)
		}
		if n := len(pl.Contributes.Settings); n > 0 {
			w.settingsLink(pl, n)
		}
	})
}

func (w *prefsWindow) pluginToggle(pl *plugin.Plugin, initial bool) ui.Element {
	on := ui.NewSignal(initial)
	ui.Watch(on.Get, func(value, _ bool) {
		if value != !pl.Stats().Disabled {
			w.setPluginSetting(pl.Name, "enabled", value, pl.DefaultOn())
		}
	})
	return w.toggle(on)
}

// settingsLink says how many settings a plugin has, under its row, and
// opens its details, where they are set.
func (w *prefsWindow) settingsLink(pl *plugin.Plugin, n int) {
	p := w.pal
	b := ui.ButtonBase().Key("settings-link").Style(style.Margin(0, 0, 0, tileIndent-6), style.Padding(3, 6), style.Gap(6), style.Radius(6), style.AlignSelf(style.Start), style.Align(style.Center)).Label(locales.PluginsDetails(pl.Title()))
	hover := ui.NewSignal(false)
	b.OnHover(hover.Set).Style(style.Hover(style.Background(p.hover)), hoverFade)
	pressPose(b)
	b.Children(func() {
		ui.Icon(iconSettings()).Style(style.FontSize(12), style.TextColor(p.faint))
		ui.Text(locales.PluginsSettingsCount(n)).Key("label").Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true),
			style.When(hover.Get, style.TextColor(p.text)), hoverFade)
		ui.Icon(iconChevronRight()).Key("go").Style(style.FontSize(10.5), style.TextColor(p.faint), style.When(hover.Get, style.X(2)), hoverFade)
	})
	b.OnClick(func() {
		w.openDetail(pl.Name)
	})
}

// confirmRemove asks to remove a plugin, as its button was clicked,
// indent in from the start.
func (w *prefsWindow) confirmRemove(pl *plugin.Plugin, indent float32) {
	p := w.pal
	pg := &w.plugins
	ui.Row().Key("confirm-remove").Style(style.Padding(8, 8, 8, 12), style.Margin(0, 0, 0, indent), style.Gap(8), style.Radius(8), style.Align(style.Center), style.Background(p.dangerFg.Alpha(0.08)), style.BorderWidth(1), style.BorderColor(p.dangerFg.Alpha(0.28))).Style(popIn).Children(func() {
		ui.Icon(iconTrash()).Style(style.FontSize(13), style.TextColor(p.dangerFg), style.NoShrink(true))
		ui.Text(locales.PluginsRemoveAsk(pl.Title())).Style(style.FontSize(12), style.TextColor(p.text), style.Grow(1), style.Shrink(1), style.MinWidth(0))
		ui.Button(locales.ButtonCancel()).Key("cancel").Style(style.FontSize(12), style.Padding(3, 10)).OnClick(func() {
			pg.confirm = ""
			w.changed()
		})
		w.dangerButton("remove-yes", locales.PluginsRemove()).OnClick(func() {
			pg.confirm = ""
			w.removePlugin(pl.Name)
		})
	})
}

// removePlugin removes a plugin's folder in the background.
func (w *prefsWindow) removePlugin(name string) {
	pg := &w.plugins
	if pg.busy != "" {
		return
	}
	pg.busy, pg.target, pg.err, pg.errFor = locales.PluginsRemoving(name), name, "", ""
	w.changed()
	go func() {
		err := plugin.Remove(plugin.UserDirs().Plugins, name)
		w.post(func() {
			pg.busy, pg.target = "", ""
			if err != nil {
				pg.err, pg.errFor = err.Error(), name
				return
			}
			w.notes = append(w.notes, ui.Toast{ID: "removed-" + name, Title: locales.PluginsRemoved(name)})
			go plugins.reg.Load()
		})
	}()
}

// installCard installs a plugin from a Git URL, owner/repo, or a name of
// the index.
func (w *prefsWindow) installCard() {
	p := w.pal
	pg := &w.plugins
	source := w.bindPrefText(&pg.source)
	disabled := func() bool {
		w.changes()
		return strings.TrimSpace(source.Get()) == "" || pg.busy != ""
	}
	install := func() {
		if !disabled() {
			w.installPlugin(strings.TrimSpace(source.Peek()), "")
		}
	}
	w.card("plugins-install", func() {
		ui.Column().Style(style.Padding(14, 16), style.Gap(10)).Children(func() {
			ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Icon(iconDownload()).Style(style.FontSize(13), style.TextColor(p.muted), style.NoShrink(true))
				ui.Text(locales.PluginsInstallTitle()).Style(style.FontSize(13), style.FontWeight(500), style.TextColor(p.text))
			})
			ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.TextInput(source).OnSubmit(install).
					Placeholder(locales.PluginsInstallPlaceholder()).Key("plugins-source").Style(style.Grow(1), style.FontSize(12.5)).
					Label(locales.PluginsInstallTitle())
				button := w.primaryButton("plugins-install-go", locales.PluginsInstall(), disabled).Style(style.Padding(4, 12)).OnClick(install)
				pressPose(button)
			})
			ui.DynamicOn(w.pluginActivity, func(pluginActivity) {
				w.busyLine("", 0)
				w.errNote("", 0)
			})
		})
	})
}

// installPlugin installs a plugin in the background, as the command does;
// target is the entry of the index whose row shows it, "" for one typed.
func (w *prefsWindow) installPlugin(spec, target string) {
	pg := &w.plugins
	if pg.busy != "" {
		return
	}
	pg.busy, pg.target, pg.err, pg.errFor = locales.PluginsInstalling(spec), target, "", ""
	w.changed()
	dir := plugin.UserDirs().Plugins
	index := make([]plugin.IndexEntry, len(pg.index))
	for i, e := range pg.index {
		index[i] = e.IndexEntry
	}
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		url, ref, byName := plugin.SplitSpec(spec)
		var err error
		if byName {
			if len(index) == 0 {
				index, err = plugin.FetchIndex(ctx, nil)
			}
			found := false
			for _, e := range index {
				if e.Name == url {
					url, found = e.Repository, true
				}
			}
			if err == nil && !found {
				err = fmt.Errorf("%s", locales.PluginsNotInIndex(url))
			}
		}
		var m *plugin.Manifest
		if err == nil {
			m, err = plugin.Install(ctx, dir, url, ref)
		}
		w.post(func() {
			pg.busy, pg.target = "", ""
			if err != nil {
				pg.err, pg.errFor = err.Error(), target
				return
			}
			if target == "" {
				pg.source = ""
			}
			w.notes = append(w.notes, ui.Toast{ID: "installed-" + m.Name, Title: locales.PluginsInstalled(m.Name)})
			if plugins != nil {
				go plugins.reg.Load()
			}
		})
	}()
}

// post runs fn on the main thread and draws the window.
func (w *prefsWindow) post(fn func()) {
	mygo.RunOnMain(func() {
		fn()
		w.invalidate()
	})
}

// updatePlugin updates a plugin installed from Git in the background.
func (w *prefsWindow) updatePlugin(name string) {
	pg := &w.plugins
	if pg.busy != "" {
		return
	}
	pg.busy, pg.target, pg.err, pg.errFor = locales.PluginsUpdating(name), name, "", ""
	w.changed()
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
		defer cancel()
		changed, err := plugin.Update(ctx, plugin.UserDirs().Plugins, name)
		w.post(func() {
			pg.busy, pg.target = "", ""
			switch {
			case err != nil:
				pg.err, pg.errFor = err.Error(), name
			case changed:
				plugins.updated(name)
				w.notes = append(w.notes, ui.Toast{ID: "updated-" + name, Title: locales.PluginsUpdated(name)})
				go plugins.reg.Load()
			default:
				w.notes = append(w.notes, ui.Toast{ID: "uptodate-" + name, Title: locales.PluginsUpToDate(name)})
			}
		})
	}()
}

// pluginSettingControl edits a setting of a plugin by its type.
func (w *prefsWindow) pluginSettingControl(name, key string, def plugin.SettingContrib, raw func() json.RawMessage) {
	switch {
	case def.Type == "boolean":
		value := prefSignal(func() bool {
			var on bool
			json.Unmarshal(raw(), &on)
			return on
		}, func(a, b bool) bool { return a == b }, func(on bool) {
			w.setPluginSetting(name, key, on, nil)
		})
		w.toggle(value).Key("control").Label(key)
	case len(def.Enum) > 0:
		value := prefSignal(func() int {
			var v string
			json.Unmarshal(raw(), &v)
			return max(slices.Index(def.Enum, v), 0)
		}, func(a, b int) bool { return a == b }, func(n int) {
			w.setPluginSetting(name, key, def.Enum[n], nil)
		})
		w.segmented("seg-"+name+"-"+key, value, def.Enum, key, nil)
	default:
		id := "plugin:" + name + "." + key
		read := func() string {
			data := raw()
			var text string
			if json.Unmarshal(data, &text) == nil {
				return text
			}
			var words []string
			if def.Type == "array" && json.Unmarshal(data, &words) == nil {
				return strings.Join(words, " ")
			}
			return strings.TrimSpace(string(data))
		}
		text := ui.NewSignal(read())
		input := ui.TextInput(text)
		input.Key("control").Style(style.Width(200), style.FontSize(12.5)).Label(key)
		input.OnSubmit(w.trackDraft(id, input.Element, text, read, func(v any) {
			text, _ := v.(string)
			var out any = text
			switch def.Type {
			case "number":
				var f float64
				if _, err := fmt.Sscan(text, &f); err == nil {
					out = f
				}
			case "array":
				out = strings.Fields(text)
			}
			w.setPluginSetting(name, key, out, nil)
		}))
	}
}

// setPluginSetting sets plugins.<name>.<key> in settings.json, or takes it
// away when v is deflt, as "enabled" is when it matches the plugin's default.
func (w *prefsWindow) setPluginSetting(name, key string, v, deflt any) {
	w.set("plugins", withPluginSetting(w.m.s.Prefs.Plugins, name, key, v, deflt))
	if plugins != nil {
		plugins.syncPrefs()
		plugins.Changed()
		plugins.reg.Emit("settings.changed", map[string]any{})
	}
}

// withPluginSetting is the plugins' settings all, with the setting of key
// of the plugin of name v, or left out as deflt.
func withPluginSetting(all map[string]json.RawMessage, name, key string, v, deflt any) json.RawMessage {
	all = maps.Clone(all)
	if all == nil {
		all = map[string]json.RawMessage{}
	}
	var obj map[string]json.RawMessage
	json.Unmarshal(all[name], &obj)
	if obj == nil {
		obj = map[string]json.RawMessage{}
	}
	if deflt != nil && v == deflt {
		delete(obj, key)
	} else {
		data, _ := json.Marshal(v)
		obj[key] = data
	}
	if len(obj) == 0 {
		delete(all, name)
	} else {
		data, _ := json.Marshal(obj)
		all[name] = data
	}
	data, _ := json.Marshal(all)
	return data
}

// skippedPluginKeys are the shortcuts of plugins that keys Lidelle or the
// user bind took.
func (w *prefsWindow) skippedPluginKeys() []plugin.KeyContrib {
	if len(w.m.wins) == 0 {
		return nil
	}
	return w.m.wins[0].a.skippedKeys()
}

// skippedKeyRow offers a shortcut a plugin could not take, which a click
// writes to keybindings.json, where it wins.
func (w *prefsWindow) skippedKeyRow(i int, k plugin.KeyContrib) {
	p := w.pal
	row := ui.Row().Key(fmt.Sprintf("plugins-key-%d", i)).Style(style.Padding(10, 16), style.Gap(10), style.Align(style.Center))
	w.rowHover(row, i > 0)
	row.Children(func() {
		ui.Text(k.Command).Style(style.Font(w.monoFont()), style.FontSize(11.5), style.TextColor(p.text), style.Grow(1), style.Shrink(1), style.SingleLine(true))
		ui.Text(k.Key).Style(style.Font(w.monoFont()), style.FontSize(11.5), style.TextColor(p.muted))
		ui.Button(locales.PluginsUseShortcut()).Key("use").Style(style.FontSize(12), style.Padding(3, 10)).OnClick(func() {
			path := keymap.Path(w.m.s.Path())
			data, _ := os.ReadFile(path)
			if len(data) == 0 {
				data = []byte("[]\n")
			}
			out, err := keymap.Edit(data, nil, []keymap.Entry{{Key: k.Key, Command: k.Command, When: k.When}})
			if err == nil {
				err = os.WriteFile(path, out, 0o644)
			}
			if err != nil {
				w.errors = append(w.errors, err.Error())
			}
		})
	})
}

// indexCard lists the plugins of the index, read as it first shows, to
// install one: placeholders while it is read, what reading it failed with
// and a button to try again, or what the filter finds of it.
func (w *prefsWindow) indexCard() {
	p := w.pal
	pg := &w.plugins
	if !pg.indexOK && !pg.reading {
		w.readIndex()
	}
	type indexState struct {
		reading bool
		err     string
		count   int
	}
	type rowState struct {
		pluginActivity
		installed bool
	}
	state := ui.NewMemo(func() indexState {
		w.changes()
		return indexState{pg.reading, pg.indexErr, len(pg.index)}
	})
	ui.DynamicOn(func() int { return state.Get().count }, func(count int) {
		w.sectionLabel("plugins-index-head", locales.PluginsIndex(), count)
	})
	w.card("plugins-index", func() {
		ui.DynamicOn(state.Get, func(current indexState) {
			switch {
			case current.reading:
				w.indexPlaceholders()
				return
			case current.err != "":
				ui.Column().Key("index-failed").Style(style.Padding(14, 16), style.Gap(10), style.Align(style.Start)).Children(func() {
					w.note("index-err", iconCloudAlert(), p.dangerFg, current.err, nil)
					ui.Button(locales.PluginsIndexRetry()).Key("index-retry").Style(style.FontSize(12), style.Padding(3, 10)).OnClick(func() {
						w.readIndex()
						w.changed()
					})
				})
				return
			case current.count == 0:
				w.emptyState("index-empty", iconBox(), locales.PluginsIndexEmpty())
				return
			}
			filter := w.bindPrefText(&pg.filter)
			ui.Row().Style(style.Padding(12, 16, 6, 16)).Children(func() {
				ui.SearchField(filter).Placeholder(locales.PluginsIndexFilter()).Key("plugins-index-filter").Style(style.Grow(1)).Label(locales.PluginsIndexFilter())
			})
			fadeIn(ui.Column().Key("index-list")).Children(func() {
				ui.DynamicOn(filter.Get, func(query string) {
					shown := w.indexMatching(query)
					if len(shown) == 0 {
						ui.Text(locales.PluginsIndexNoMatch(strings.TrimSpace(query))).Key("index-none").Style(style.FontSize(12), style.TextColor(p.muted), style.Padding(18, 16, 22, 16), style.AlignSelf(style.Center)).Style(revealFade)
					}
					for i, n := range shown {
						ui.DynamicOn(func() rowState {
							return rowState{w.pluginActivity(), pg.installed[pg.index[n].Name]}
						}, func(rowState) {
							w.indexRow(&pg.index[n], i > 0)
						})
					}
				})
			})
		})
	})
}

// readIndex reads the index in the background.
func (w *prefsWindow) readIndex() {
	pg := &w.plugins
	pg.reading, pg.indexErr = true, ""
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		entries, err := plugin.FetchIndex(ctx, nil)
		items := indexItems(entries)
		w.post(func() {
			pg.reading, pg.indexOK = false, true
			pg.index, pg.shownFor, pg.shown = items, "", nil
			if err != nil {
				pg.indexErr = locales.PluginsIndexFailed(err.Error())
			}
		})
	}()
}

// indexItems are the entries of the index as their rows show them.
func indexItems(entries []plugin.IndexEntry) []indexItem {
	items := make([]indexItem, len(entries))
	for i, e := range entries {
		title := e.DisplayName
		if title == "" {
			title = e.Name
		}
		items[i] = indexItem{IndexEntry: e, title: title, initial: initial(title), source: repoName(e.Repository),
			hay: strings.ToLower(e.Name + " " + e.DisplayName + " " + e.Description + " " + e.Author + " " + strings.Join(e.Tags, " "))}
	}
	return items
}

// indexShown are the entries of the index the filter finds, found anew
// as it changes, not as each frame draws.
func (w *prefsWindow) indexShown() []int {
	return w.indexMatching(w.plugins.filter)
}

func (w *prefsWindow) indexMatching(query string) []int {
	pg := &w.plugins
	q := strings.ToLower(strings.TrimSpace(query))
	if pg.shown != nil && pg.shownFor == q {
		return pg.shown
	}
	pg.shown, pg.shownFor = pg.shown[:0], q
	if pg.shown == nil {
		pg.shown = make([]int, 0, len(pg.index))
	}
	for i := range pg.index {
		if q == "" || strings.Contains(pg.index[i].hay, q) {
			pg.shown = append(pg.shown, i)
		}
	}
	return pg.shown
}

// indexRow is an entry of the index: its tile, name, what it does and
// where it is, and Install, or a mark once it is installed.
func (w *prefsWindow) indexRow(e *indexItem, rule bool) {
	p := w.pal
	pg := &w.plugins
	installed := pg.installed[e.Name]
	row := ui.Column().Key("index-"+e.Name).Style(style.Padding(10, 16), style.Gap(8))
	w.rowHover(row, rule)
	row.Children(func() {
		ui.Row().Style(style.Gap(12), style.Align(style.Center)).Children(func() {
			w.tile(e.initial, nil, installed)
			ui.Column().Style(style.Gap(2), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
				ui.Text(e.title).Style(style.FontSize(12.5), style.FontWeight(600), style.TextColor(p.text), style.SingleLine(true))
				if e.Description != "" {
					ui.Text(e.Description).Style(style.FontSize(12), style.LineHeight(1.4), style.TextColor(p.muted))
				}
				ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Padding(1, 0, 0, 0)).Children(func() {
					ui.Text(e.source).Style(style.FontSize(11), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
					if e.Author != "" {
						ui.Text("·").Style(style.FontSize(11), style.TextColor(p.faint))
						ui.Text(locales.PluginsBy(e.Author)).Style(style.FontSize(11), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
					}
					for _, tag := range e.Tags {
						w.pill("tag-"+tag, tag, p.muted, false)
					}
				})
			})
			ui.Row().Style(style.NoShrink(true), style.Align(style.Center)).Children(func() {
				switch {
				case pg.busy != "" && pg.target == e.Name:
					ui.Spinner().Key("installing").Style(style.Width(13), style.Height(13)).Style(style.Margin(0, 8)).Label(pg.busy)
				case installed:
					ui.Row().Key("installed").Style(style.Gap(5), style.Align(style.Center)).Style(revealFade).Children(func() {
						ui.Icon(iconCheck()).Style(style.FontSize(12), style.TextColor(p.addedFg))
						ui.Text(locales.PluginsInstalledMark()).Style(style.FontSize(11.5), style.TextColor(p.muted))
					})
				default:
					b := ui.Button(locales.PluginsInstall()).Key("install").Style(style.FontSize(12), style.Padding(3, 10)).Disabled(pg.busy != "")
					pressPose(b)
					b.OnClick(func() {
						w.installPlugin(e.Repository, e.Name)
					})
				}
			})
		})
		w.errNote(e.Name, tileIndent)
	})
}

// indexPlaceholders stand where the index's rows will, while it is read:
// a tile and the lines of a row, which glow and fade, or keep still with
// less motion.
func (w *prefsWindow) indexPlaceholders() {
	c := ui.Current()
	p := w.pal
	ui.Column().Key("index-reading").Label(locales.PluginsIndexReading()).Style(revealFade).Children(func() {
		for i, width := range []float32{0.42, 0.56, 0.34} {
			ui.Box().Key(fmt.Sprintf("placeholder-%d", i)).Style(style.Height(62)).Draw(func(pt *ui.Painter, r ui.Rect) {
				glow := float32(0.5)
				if !c.Preferences().ReduceMotion {
					t := float64(pt.Now().UnixMilli()%1400) / 1400
					glow = float32(0.5 - 0.5*math.Cos(2*math.Pi*t))
					pt.RepaintNext()
				}
				col := p.text.Alpha(0.05 + 0.04*glow)
				if i > 0 {
					pt.Fill(ui.Rect{X: r.X + 16, Y: r.Y, W: r.W - 32, H: 1}, p.border, 0)
				}
				pt.Fill(ui.Rect{X: r.X + 16, Y: r.Y + 14, W: 34, H: 34}, col, 9)
				x, span := r.X+62, r.W-62-16
				pt.Fill(ui.Rect{X: x, Y: r.Y + 17, W: span * width, H: 10}, col, 5)
				pt.Fill(ui.Rect{X: x, Y: r.Y + 35, W: span * (width + 0.3), H: 8}, col, 4)
			})
		}
	})
}
