package main

import (
	"math"
	"testing"

	"lidelle/internal/settings"
	"lidelle/locales"
)

func TestPaneDividerResetAndMoveTab(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	a.openFile(h.path("main.go"), true)
	h.settle()
	first := a.activeTab()
	a.run("view.moveTabSplitDown")
	h.settle()
	upper, lower := a.cols[0], a.cols[1]
	if shape(a) != "[{AB}]" || upper.tab() != nil || lower.tab() != first {
		t.Fatalf("move to a new split left %s", shape(a))
	}
	a.openFileIn(upper, 0, h.path("README.md"), false)
	h.settle()
	top, bottom := editorBox(t, h.tt, "README.md"), editorBox(t, h.tt, "main.go")
	x, y := top.X+top.W/2, top.Y+top.H+2
	h.drag(x, y, x, y+500)
	after := editorBox(t, h.tt, "main.go")
	if after.H >= bottom.H || after.H < minColumnH-tabStripH-45 {
		t.Fatalf("drag should shrink the lower pane within its minimum: %v → %v", bottom, after)
	}
	y = after.Y - (bottom.Y - (top.Y + top.H)) + 2
	h.tt.ClickAt(x, y)
	h.tt.ClickAt(x, y)
	h.settle()
	if math.Abs(float64(upper.weight-lower.weight)) > .01 {
		t.Fatalf("double click left weights %v and %v", upper.weight, lower.weight)
	}

	a.focusPane(upper)
	a.toggleZoomPane()
	h.settle()
	if a.zoomed != upper {
		t.Fatal("the pane was not zoomed")
	}
	a.run("view.focusDown")
	h.settle()
	if a.column() != lower || a.zoomed != nil {
		t.Fatal("focusing below did not exit the zoom and focus the lower pane")
	}
	a.run("view.moveTabNextPane")
	h.settle()
	if len(a.cols) != 1 || a.activeTab() != first {
		t.Fatal("moving a tab to the next pane did not wrap")
	}
}

func TestPaneDragTabToBottomEdge(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	a.openFile(h.path("main.go"), true)
	a.openFile(h.path("go.mod"), true)
	h.settle()
	tab, ok := h.tt.Find(locales.CloseName("go.mod"))
	if !ok {
		t.Fatal("tab did not open")
	}
	body := editorBox(t, h.tt, "go.mod")
	h.drag(tab.X-8, tab.Y+tab.H/2, body.X+body.W/2, body.Y+body.H-12)
	if shape(a) != "[{AB}]" || a.cols[0].tab().name() != "main.go" || a.cols[1].tab().name() != "go.mod" {
		t.Fatalf("dropping at the bottom created %s", shape(a))
	}
}

func TestPaneCommandsNavigateAndRearrange(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	a.openFile(h.path("main.go"), true)
	h.settle()
	a.splitRight()
	a.splitDown()
	h.settle()
	left, upper, lower := a.cols[0], a.cols[1], a.cols[2]
	for _, step := range []struct {
		command string
		want    *column
	}{
		{"view.focusUp", upper}, {"view.focusDown", lower}, {"view.focusLeft", left},
		{"view.focusRight", upper}, {"view.nextColumn", lower}, {"view.prevColumn", upper},
	} {
		a.run(step.command)
		h.settle()
		if got := a.column(); got != step.want {
			t.Fatalf("%s focused pane %d, want %d", step.command, got.id, step.want.id)
		}
	}
	a.run("view.swapPanes")
	h.settle()
	if a.cols[2] != upper || a.column() != upper {
		t.Fatal("swap did not keep focus on the moved pane")
	}
	a.run("view.rotatePanes")
	h.settle()
	if shape(a) != "[ABC]" || a.column() != upper {
		t.Fatalf("rotate: %s", shape(a))
	}
	a.run("view.equalizePanes")
	for _, col := range a.cols {
		if col.weight != 1 {
			t.Fatalf("equalize gave pane %d weight %v", col.id, col.weight)
		}
	}
	a.run("view.closePane")
	h.settle()
	if len(a.cols) != 2 {
		t.Fatal("close pane did not remove its tabs and layout slot")
	}
}

func TestPaneSessionRestoresWhenSwitchingProjects(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	a.openFile(h.path("main.go"), true)
	h.settle()
	a.splitRight()
	a.newEmptyColumn(true)
	h.settle()
	root := a.root
	a.switchTo(t.TempDir())
	h.settle()
	a.switchTo(root)
	h.settle()
	if shape(a) != "[A{BC}]" || a.col != 2 || a.column().tab() != nil || !h.tt.Focused("Empty Column") {
		t.Fatalf("switched project restored %s, active pane %d", shape(a), a.col)
	}
}

func TestRestoredPaneWeightsBelongToTree(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	first, second := a.newColumn(), a.newColumn()
	a.restorePanes(nil, []*column{first, second}, &settings.Pane{Column: -1, Down: true, Kids: []settings.Pane{
		{Column: 0, Weight: 3}, {Column: 1, Weight: 1},
	}})
	if shape(a) != "[{AB}]" || first.weight != 3 || second.weight != 1 {
		t.Fatalf("restored %s with weights %v and %v", shape(a), first.weight, second.weight)
	}
}
