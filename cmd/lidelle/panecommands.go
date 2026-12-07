package main

import (
	"slices"

	"github.com/egoist/mygo/ui"
)

func (a *app) focusPane(col *column) {
	a.col = slices.Index(a.cols, col)
	if a.zoomed != nil && a.zoomed != col {
		a.restoreZoomPane()
	}
	if col.tab() == nil {
		a.cancelEditorFocus()
		col.holds = holdAsked
	}
	a.usedTab(col.tab())
	a.find.stale = true
	a.focusColumn()
	a.rememberTabs()
}

// paneRects assigns each pane its share of a unit rectangle. Directional
// focus uses the full layout, even when Zoom Pane hides part of it.
func (p *tile) paneRects(r ui.Rect, visit func(*column, ui.Rect)) {
	if p.col != nil {
		visit(p.col, r)
		return
	}
	var total float32
	for _, k := range p.kids {
		total += k.share()
	}
	var offset float32
	for _, k := range p.kids {
		share := k.share() / total
		child := r
		if p.down {
			child.Y, child.H = r.Y+r.H*offset, r.H*share
		} else {
			child.X, child.W = r.X+r.W*offset, r.W*share
		}
		k.paneRects(child, visit)
		offset += share
	}
}

func (a *app) focusPaneToward(vertical, forward bool) {
	from := a.column()
	whole := ui.Rect{W: 1, H: 1}
	var origin ui.Rect
	orient := func(r ui.Rect) ui.Rect {
		if vertical {
			return ui.Rect{X: r.Y, Y: r.X, W: r.H, H: r.W}
		}
		return r
	}
	a.layout.paneRects(whole, func(col *column, r ui.Rect) {
		if col == from {
			origin = orient(r)
		}
	})
	distance := func(v float32) float32 { return max(v, -v) }
	var target *column
	var bestGap, bestCenter float32
	a.layout.paneRects(whole, func(col *column, r ui.Rect) {
		r = orient(r)
		gap := origin.X - (r.X + r.W)
		if forward {
			gap = r.X - (origin.X + origin.W)
		}
		const epsilon = 0.00001
		overlap := min(origin.Y+origin.H, r.Y+r.H) - max(origin.Y, r.Y)
		if col == from || gap < -epsilon || overlap <= epsilon {
			return
		}
		center := distance(origin.Y + origin.H/2 - r.Y - r.H/2)
		if target == nil || gap < bestGap-epsilon || distance(gap-bestGap) <= epsilon && center < bestCenter-epsilon {
			target, bestGap, bestCenter = col, gap, center
		}
	})
	if target != nil {
		a.focusPane(target)
	}
}

func (a *app) moveTabToSplit(down bool) {
	col := a.column()
	if t := col.tab(); t != nil {
		a.placeTab(t, a.splitTile(col.node, true, down), 0, true)
	}
}

func (a *app) moveTabToNextPane() {
	if t := a.activeTab(); t != nil && len(a.cols) > 1 {
		to := a.cols[(a.col+1)%len(a.cols)]
		a.moveTab(t, to, len(to.tabs))
	}
}

func (a *app) swapPanes() {
	col := a.column()
	n, g := col.node, col.node.parent
	if len(g.kids) < 2 {
		return
	}
	i := g.at(n)
	j := (i + 1) % len(g.kids)
	other := g.kids[j]
	nShare, otherShare := n.share(), other.share()
	n.setShare(otherShare)
	other.setShare(nShare)
	g.kids[i], g.kids[j] = other, n
	a.syncCols(col)
	a.focusPane(col)
}

func (a *app) rotatePanes() {
	col := a.column()
	g := col.node.parent
	if len(g.kids) < 2 {
		return
	}
	g.down = !g.down
	if g.parent == nil && g.down {
		a.layout = a.newTile(nil)
		a.layout.kids = []*tile{g}
		g.parent = a.layout
		a.tileMoved(g)
	}
	a.normalize(a.layout)
	a.syncCols(col)
	a.focusPane(col)
}

func (a *app) equalizePanes() {
	if len(a.cols) < 2 {
		return
	}
	a.layout.equalize()
	a.rememberTabs()
	a.invalidate()
}

func (p *tile) equalize() {
	for _, k := range p.kids {
		k.setShare(1)
		k.equalize()
	}
}

func (a *app) closePane() {
	col := a.column()
	a.closeTabs(slices.Clone(col.tabs), func() {
		if len(a.cols) > 1 {
			col.locked = false
			a.removeColumn(col)
		}
		a.focusPane(a.column())
	}, nil)
}

// minimum is the room needed by every descendant along an axis.
func (p *tile) minimum(down bool) float32 {
	if p.col != nil {
		if down {
			return minColumnH
		}
		return minColumnW
	}
	var size float32
	for _, k := range p.kids {
		room := k.minimum(down)
		if p.down == down {
			size += room
		} else {
			size = max(size, room)
		}
	}
	return size
}

func (a *app) resizePanes(prev, next *tile, size, total, delta float32, reset bool) {
	down := prev.parent.down
	scale := total / size
	lo := prev.minimum(down)*scale - prev.share()
	hi := next.share() - next.minimum(down)*scale
	if lo > hi {
		return
	}
	by := delta * scale
	if reset {
		by = (next.share() - prev.share()) / 2
	}
	by = clamp(by, lo, hi)
	if by != 0 {
		prev.setShare(prev.share() + by)
		next.setShare(next.share() - by)
		a.rememberTabs()
		a.invalidate()
	}
}
