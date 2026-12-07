package main

import (
	"reflect"
	"slices"
	"testing"

	"lidelle/locales"
)

func TestProjectedChildKeepsNestedLayoutPath(t *testing.T) {
	root := &tile{}
	group := &tile{parent: root}
	leaf := &tile{parent: group}
	sibling := &tile{parent: root}
	if projectedChild(root, leaf) != group || projectedChild(group, leaf) != leaf || projectedChild(sibling, leaf) != nil {
		t.Fatal("the projection did not follow just the leaf's ancestors")
	}
}

func TestZoomPanePreservesNestedEditors(t *testing.T) {
	hs, left, right := splitHarness(t, func(hs *harness) string { return hs.longFile("long.go", 300) })
	a, tt := hs.a, hs.tt
	a.splitDown()
	hs.settle()
	a.openFile(hs.path("go.mod"), true)
	hs.settle()
	bottom := a.column()
	a.layout.kids[0].setShare(2)
	a.layout.kids[1].setShare(3)
	bottom.weight = 0.4
	hs.scrollEditor(left, 3200)
	hs.scrollEditor(right, 5300)
	hs.place(left, 2, 5)
	hs.scrollEditor(left, 3200)
	before := a.keptPanes()
	columns := slices.Clone(a.cols)
	tabs := slices.Clone(bottom.tabs)
	active := bottom.tab()

	a.run("view.zoomPane")
	hs.settle()
	if a.zoomed != bottom || !left.hidden || !right.hidden || left.areaCol != nil || right.areaCol != nil {
		t.Fatal("zoom did not stop drawing both other panes")
	}
	if r, ok := tt.Find(a.withKey(locales.RestorePane(), "view.zoomPane")); !ok || r.W != 26 || r.H != 24 {
		t.Fatalf("missing or incorrectly sized restore button: %v", r)
	}
	if !reflect.DeepEqual(a.keptPanes(), before) || !slices.Equal(a.cols, columns) ||
		!slices.Equal(bottom.tabs, tabs) || bottom.tab() != active {
		t.Fatal("zoom changed the saved layout or tabs")
	}

	if err := tt.Click(a.withKey(locales.RestorePane(), "view.zoomPane")); err != nil {
		t.Fatal(err)
	}
	hs.settle()
	if a.zoomed != nil || left.hidden || right.hidden || left.vscroll.Y() != 3200 || right.vscroll.Y() != 5300 {
		t.Fatalf("restore did not return both editor scroll offsets: left %.1f right %.1f", left.vscroll.Y(), right.vscroll.Y())
	}
	expectSel(t, left, 2, 5)
	if !reflect.DeepEqual(a.keptPanes(), before) || a.column() != bottom || bottom.tab() != active {
		t.Fatal("restore changed the layout or the active tab")
	}
	a.run("view.zoomPane")
	hs.settle()
	a.park()
	if a.zoomed != nil || !reflect.DeepEqual(a.keptPanes(), before) {
		t.Fatal("switching projects did not restore the split")
	}
	hs.settle()
	a.run("view.zoomPane")
	hs.settle()
	a.closeTab(active, nil, nil)
	a.closeTab(bottom.tab(), nil, nil)
	hs.settle()
	if a.zoomed != nil || len(a.cols) != 2 || slices.Contains(a.cols, bottom) {
		t.Fatal("closing the zoomed pane did not restore the other two panes")
	}
}

func TestZoomPaneRestoresClampedEditorScroll(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	a.openFile(hs.longFile("scroll.go", 100), true)
	hs.settle()
	a.splitDown()
	hs.settle()
	d := a.activeEditor()
	hs.scrollEditor(d, d.vscroll.MaxY())
	before := d.vscroll.Y()
	if before <= 0 {
		t.Fatal("the split editor is not scrolled")
	}
	a.run("view.zoomPane")
	hs.settle()
	if d.vscroll.Y() >= before {
		t.Fatal("zoom did not make enough room to clamp the old scroll offset")
	}
	a.run("view.zoomPane")
	hs.settle()
	if d.vscroll.Y() != before {
		t.Fatalf("scroll after restore = %v, want %v", d.vscroll.Y(), before)
	}

	a.run("view.zoomPane")
	hs.settle()
	hs.scrollEditor(d, 2500)
	a.run("view.zoomPane")
	hs.settle()
	if d.vscroll.Y() != 2500 {
		t.Fatalf("manual scroll while zoomed = %v, want 2500 after restore", d.vscroll.Y())
	}
}

func TestZoomPaneKeepsTheActiveTabVisible(t *testing.T) {
	hs, col, _, _ := crowdedTabs(t)
	a := hs.a
	a.splitRight()
	a.activate(col, len(col.tabs)-1, true)
	hs.settle()
	before := col.tabScroll.X()
	if before <= 0 || before != col.tabScroll.MaxX() {
		t.Fatalf("last tab was not fully visible in the split: scroll %v of %v", before, col.tabScroll.MaxX())
	}
	a.toggleZoomPane()
	hs.settle()
	if col.tabScroll.X() >= before {
		t.Fatal("zoom did not clamp the tab strip's scroll")
	}
	a.toggleZoomPane()
	hs.settle()
	if col.tabScroll.X() != before {
		t.Fatalf("last tab after restoring the split: scroll %v, want %v", col.tabScroll.X(), before)
	}
}
