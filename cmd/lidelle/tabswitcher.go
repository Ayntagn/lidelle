package main

import (
	"cmp"
	"slices"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

type tabSwitcher struct {
	tabs     []*colTab
	selected int
	control  bool
	scroll   *ui.ScrollState
}

func (a *app) usedTab(t *colTab) {
	if t != nil && (a.tabSerial == 0 || t.recent != a.tabSerial) {
		a.tabSerial++
		t.recent = a.tabSerial
	}
}

func (a *app) switchRecentTab(by int) {
	if a.tabSwitch == nil {
		active := a.activeTab()
		var tabs []*colTab
		for _, col := range a.cols {
			tabs = append(tabs, col.tabs...)
		}
		if len(tabs) < 2 {
			return
		}
		a.usedTab(active)
		slices.SortStableFunc(tabs, func(a, b *colTab) int { return cmp.Compare(b.recent, a.recent) })
		at := slices.Index(tabs, active)
		if at < 0 && by < 0 {
			at = 0
		}
		a.tabSwitch = &tabSwitcher{tabs: tabs, selected: at, scroll: ui.NewScrollState()}
	}
	s := a.tabSwitch
	s.selected = (s.selected + by + len(s.tabs)) % len(s.tabs)
	a.invalidate()
}

func (a *app) chooseRecentTab(t *colTab) {
	a.tabSwitch = nil
	if col, i := a.locate(t); col != nil {
		a.activate(col, i, true)
	} else if a.focus != paneTerminal {
		a.focusColumn()
	}
	a.invalidate()
}

func (a *app) tabSwitcherView() {
	ui.DynamicOn(func() *tabSwitcher { a.uiChanges(); return a.tabSwitch }, func(s *tabSwitcher) {
		if s != nil {
			a.tabSwitcherSheet(s)
		}
	})
}

func (a *app) tabSwitcherSheet(s *tabSwitcher) {
	c, p := ui.Current(), a.pal
	ui.Watch(func() bool { return c.Modifiers()&ui.Ctrl != 0 }, func(held, _ bool) {
		if s.control && !held {
			a.post(func() {
				if a.tabSwitch == s {
					a.chooseRecentTab(s.tabs[s.selected])
				}
			})
		}
		s.control = held
	})
	choose := func(t *colTab) { a.chooseRecentTab(t); a.changed() }
	a.modalSheet(func() bool { choose(nil); return true }, func(box ui.Element) {
		box.Key("recent-tabs").Style(style.Width(440), style.Overflow(style.Clip)).Label(locales.RecentTabs()).Focusable().FocusRing(false).AutoFocus()
		a.takeKeys(box, placeNone, func(ev ui.InputEvent) bool {
			if ev.Kind != ui.InputKeyDown {
				return false
			}
			switch {
			case ev.Key == ui.KeyEnter && ev.Mods == 0:
				choose(s.tabs[s.selected])
			case ev.Key == ui.KeyDown && ev.Mods == 0:
				a.switchRecentTab(1)
			case ev.Key == ui.KeyUp && ev.Mods == 0:
				a.switchRecentTab(-1)
			case ev.Key == ui.KeyTab && ev.Mods == ui.Ctrl && !a.keyBound(ev.Mods, ev.Key) && !a.keys.Removes(commandNames("go.mruNext")...):
				a.switchRecentTab(1)
			case ev.Key == ui.KeyTab && ev.Mods == ui.Ctrl|ui.Shift && !a.keyBound(ev.Mods, ev.Key) && !a.keys.Removes(commandNames("go.mruPrevious")...):
				a.switchRecentTab(-1)
			default:
				return false
			}
			a.changed()
			return true
		})
		box.Children(func() {
			ui.Text(locales.RecentTabs()).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(p.muted), style.Padding(8, 12))
			ui.ScrollView().Key("tab-switch-rows").TrackScroll(s.scroll).Style(style.MaxHeight(280), style.Padding(4, 6, 6, 6)).Children(func() {
				for i, t := range s.tabs {
					on := func() bool { a.uiChanges(); return s.selected == i }
					a.pickerOption(t.id, t.name(), on, func(_ ui.Modifiers) { choose(t) }, func() {
						ui.Text(t.name()).Style(style.FontSize(13), style.SingleLine(true), style.NoShrink(true), style.TextColor(p.text))
						if path := t.path(); path != "" {
							ui.Text(a.relOrPath(path)).Style(style.FontSize(11), style.SingleLine(true), style.TextColor(p.muted))
						}
					}).Style(style.Height(26), style.Padding(0, 8), style.Gap(8), style.Radius(5),
						style.Dynamic(func() style.Attr {
							if on() {
								return style.Background(p.active)
							}
							return style.Of()
						}),
					).Selected(on)
				}
			})
		})
	})
}
