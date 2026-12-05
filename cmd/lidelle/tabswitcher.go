package main

import (
	"cmp"
	"slices"

	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

type tabSwitcher struct {
	tabs       []*colTab
	selected   int
	control    bool
	revealNext bool
	scroll     ui.ScrollState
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
		a.tabSwitch = &tabSwitcher{tabs: tabs, selected: at}
	}
	s := a.tabSwitch
	s.selected = (s.selected + by + len(s.tabs)) % len(s.tabs)
	s.revealNext = true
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

func (a *app) tabSwitcherView(c *ui.Context) {
	s := a.tabSwitch
	if s == nil {
		return
	}
	selected := s.tabs[s.selected]
	if s.control && c.Modifiers()&ui.Ctrl == 0 {
		a.post(func() { a.chooseRecentTab(selected) })
		return
	}
	s.control = s.control || c.Modifiers()&ui.Ctrl != 0
	p := a.pal
	ui.Overlay(c, func() {
		back := a.dialogBack(c)
		back.Children(func() {
			box := a.floating(c, ui.Column(c.Key("recent-tabs")).Width(440).MaxWidthPercent(92).
				Margin(titleBarH+8, 0, 0, 0).Radius(10), true).Clip().Role(ui.RoleDialog).Label(locales.RecentTabs())
			a.takeKeys(box.Focusable().FocusRing(false).AutoFocus(), placeNone, nil)
			box.Children(func() {
				ui.Text(c, locales.RecentTabs()).FontSize(12).FontWeight(600).TextColor(p.muted).Padding(8, 12)
				ui.Scroll(c.Key("tab-switch-rows")).TrackScroll(&s.scroll).MaxHeight(280).Padding(4, 6, 6, 6).Children(func() {
					for i, t := range s.tabs {
						row := ui.ButtonBase(c.Key(t.id)).Height(26).Padding(0, 8).Radius(5).AlignItems(ui.Center).
							Justify(ui.Start).Gap(8).Label(t.name()).Selected(i == s.selected).Transition(hoverFade)
						if i == s.selected {
							row.Background(p.active)
							if s.revealNext {
								row.ScrollIntoView()
							}
						} else if row.Hovered() {
							row.Background(p.hover)
						}
						if row.Clicked() {
							a.post(func() { a.chooseRecentTab(t) })
						}
						row.Children(func() {
							a.pickMark(c, i == s.selected)
							ui.Text(c, t.name()).FontSize(13).SingleLine().Shrink(0).TextColor(p.text)
							if path := t.path(); path != "" {
								ui.Text(c, a.relOrPath(path)).FontSize(11).SingleLine().TextColor(p.muted)
							}
						})
					}
					s.revealNext = false
				})
			})
			next := !a.keyBound(ui.Ctrl, ui.KeyTab) && !a.keys.Removes(commandNames("go.mruNext")...) && back.OverlayShortcut(ui.Ctrl, ui.KeyTab)
			prev := !a.keyBound(ui.Ctrl|ui.Shift, ui.KeyTab) && !a.keys.Removes(commandNames("go.mruPrevious")...) && back.OverlayShortcut(ui.Ctrl|ui.Shift, ui.KeyTab)
			switch {
			case box.PressedOutside(), back.OverlayShortcut(0, ui.KeyEscape):
				a.post(func() { a.chooseRecentTab(nil) })
			case back.OverlayShortcut(0, ui.KeyEnter):
				a.post(func() { a.chooseRecentTab(selected) })
			case next, back.OverlayShortcut(0, ui.KeyDown):
				a.switchRecentTab(1)
			case prev, back.OverlayShortcut(0, ui.KeyUp):
				a.switchRecentTab(-1)
			}
		})
	})
}
