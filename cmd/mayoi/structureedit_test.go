package main

import (
	"slices"
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"
)

func TestStructureEditCommentCaseAndUniqueLines(t *testing.T) {
	h, d := editHarness(t, "work.go", "alpha\nbeta\nalpha\n")
	a := h.a
	h.place(d, 0, 10)
	a.run("sel.blockComment")
	h.settle()
	expectText(t, d, "/*alpha\nbeta*/\nalpha\n")
	expectSel(t, d, 2, 12)
	a.run("sel.blockComment")
	h.settle()
	expectText(t, d, "alpha\nbeta\nalpha\n")
	expectSel(t, d, 0, 10)
	h.place(d, 0, 0)
	a.run("sel.uniqueLines")
	h.settle()
	expectText(t, d, "alpha\nbeta\n")
	a.run("sel.uppercase")
	h.settle()
	expectText(t, d, "ALPHA\nBETA\n")
	a.run("sel.titleCase")
	h.settle()
	expectText(t, d, "Alpha\nBeta\n")
	a.run("sel.lowercase")
	h.settle()
	expectText(t, d, "alpha\nbeta\n")
	h.key(ui.Cmd, ui.KeyZ)
	expectText(t, d, "Alpha\nBeta\n")
}

func TestStructureEditGoSelectionExpandsAndShrinks(t *testing.T) {
	src := "package main\n\nfunc f() {\n\tg(éclair, h())\n}\n"
	h, d := editHarness(t, "work.go", src)
	a := h.a
	start := strings.Index(src, "éclair")
	caret := start + 2
	h.place(d, caret, caret)
	previous := d.sel
	for _, selected := range []string{"éclair", "éclair, h()", "(éclair, h())"} {
		a.run("sel.expand")
		h.settle()
		if got := d.buf.Snapshot().Slice(d.sel[0], d.sel[1]); got != selected {
			t.Fatalf("expanded to %q from %v, want %q", got, previous, selected)
		}
		previous = d.sel
	}
	for range 3 {
		a.run("sel.shrink")
		h.settle()
	}
	expectSel(t, d, caret, caret)
}

func TestStructureEditFoldsRequestedLevel(t *testing.T) {
	src := "package main\n\nfunc f() {\n\tif true {\n\t\tg()\n\t}\n}\n"
	h, d := editHarness(t, "work.go", src)
	a := h.a
	a.run("edit.foldLevel")
	if a.prompt == nil || a.prompt.done("wrong") == "" {
		t.Fatal("Fold by Level did not validate its input")
	}
	if msg := a.prompt.done("2"); msg != "" {
		t.Fatal(msg)
	}
	a.prompt = nil
	h.settle()
	if got := d.foldLines(); !slices.Equal(got, []int{3}) {
		t.Fatalf("folded the wrong level: %v", got)
	}
	a.run("edit.foldAll")
	h.settle()
	if got := d.foldLines(); !slices.Equal(got, []int{2, 3}) {
		t.Fatalf("did not also fold outer level: %v", got)
	}
	a.run("edit.unfoldAll")
	h.settle()
	if len(d.foldLines()) != 0 {
		t.Fatal("Unfold All left folds")
	}
}
