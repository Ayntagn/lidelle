package main

import (
	"slices"

	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

func (a *app) toggleZoomPane() { a.zoomPane(a.column()) }

type zoomScroll struct {
	editor *editor
	x, y   float32
	tab    *colTab
	tabX   float32
}

func (a *app) zoomPane(col *column) {
	if a.zoomed != nil {
		a.restoreZoomPane()
		a.focusColumn()
		a.invalidate()
		return
	}
	at := slices.Index(a.cols, col)
	if len(a.cols) < 2 || at < 0 {
		return
	}
	a.col, a.zoomed = at, col
	a.find.stale = true
	a.zoomScroll = zoomScroll{tab: col.tab()}
	if col.tabScroll != nil {
		a.zoomScroll.tabX = col.tabScroll.X()
	}
	if tab := col.tab(); tab != nil && tab.ed != nil && tab.ed.preview == nil {
		d := tab.ed
		a.zoomScroll.editor, a.zoomScroll.x, a.zoomScroll.y = d, d.hscroll.X(), d.vscroll.Y()
	}
	for _, other := range a.cols {
		if other == col {
			continue
		}
		for _, tab := range other.tabs {
			a.hideTab(tab)
			if tab.ed != nil {
				tab.ed.areaCol = nil
			}
		}
	}
	a.focusColumn()
	a.invalidate()
}

func (a *app) restoreZoomPane() {
	s := a.zoomScroll
	if col := a.zoomed; col != nil && col.tabScroll != nil && col.tab() == s.tab {
		col.tabScroll.ScrollTo(restoreZoomOffset(col.tabScroll.X(), col.tabScroll.MaxX(), s.tabX), 0)
	}
	a.zoomed, a.zoomScroll = nil, zoomScroll{}
	if d := s.editor; d != nil && d.hscroll != nil && d.vscroll != nil {
		d.hscroll.ScrollTo(restoreZoomOffset(d.hscroll.X(), d.hscroll.MaxX(), s.x), 0)
		if y := restoreZoomOffset(d.vscroll.Y(), d.vscroll.MaxY(), s.y); y != d.vscroll.Y() {
			d.vscroll.ScrollTo(0, y)
			if d.hidden {
				d.hiddenY, d.hiddenPlaced = y, false
			}
		}
	}
}

// A larger viewport can clamp the old offset to its lowered scroll
// limit. Recover that offset unless the editor moved elsewhere.
func restoreZoomOffset(current, limit, previous float32) float32 {
	if current < previous && current >= limit-0.5 {
		return previous
	}
	return current
}

func (a *app) zoomPaneButton(col *column) {
	ui.Show(func() bool {
		a.uiChanges()
		return len(a.cols) > 1
	}, func() {
		ui.DynamicOn(func() bool { a.uiChanges(); return a.zoomed == col }, func(zoomed bool) {
			icon, label := iconMaximize(), locales.CmdViewZoomPane()
			if zoomed {
				icon, label = iconMinimize(), locales.RestorePane()
			}
			a.iconButton(icon, a.withKey(label, "view.zoomPane"), zoomed).OnClick(func() {
				a.post(func() { a.zoomPane(col) })
			})
		})
	})
}

// projectedChild returns the child to draw on the path to the zoomed
// column, preserving the column's UI identity through its ancestors.
func projectedChild(group, leaf *tile) *tile {
	for child := leaf; child != nil; child = child.parent {
		if child.parent == group {
			return child
		}
	}
	return nil
}
