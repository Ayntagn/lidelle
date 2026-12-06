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
	if tab := col.tab(); tab != nil && tab.ed != nil && tab.ed.preview == nil {
		d := tab.ed
		a.zoomScroll = zoomScroll{editor: d, x: d.hscroll.X, y: d.vscroll.Y}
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
	if a.zoomed != nil {
		// The wider strip may have scrolled back while zoomed.
		a.zoomed.revealed = 0
	}
	s := a.zoomScroll
	a.zoomed, a.zoomScroll = nil, zoomScroll{}
	if d := s.editor; d != nil {
		d.hscroll.X = restoreZoomOffset(d.hscroll.X, d.hscroll.MaxX, s.x)
		if y := restoreZoomOffset(d.vscroll.Y, d.vscroll.MaxY, s.y); y != d.vscroll.Y {
			d.vscroll.Y = y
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

func (a *app) zoomPaneButton(c *ui.Context, col *column) {
	if len(a.cols) < 2 {
		return
	}
	icon, label := iconMaximize, locales.CmdViewZoomPane()
	if a.zoomed == col {
		icon, label = iconMinimize, locales.RestorePane()
	}
	if a.iconButton(c.Key("zoom-pane"), icon, a.withKey(label, "view.zoomPane"), a.zoomed == col).Clicked() {
		a.post(func() { a.zoomPane(col) })
	}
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
