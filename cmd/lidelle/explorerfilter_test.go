package main

import (
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"testing"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

func TestExplorerFilterProjectsCachedPaths(t *testing.T) {
	root := t.TempDir()
	paths := newFilteredPaths(root, "Pkg report", []string{
		"pkg/z/Report.txt", "pkg/a/REPORT.md", "pkg/z/Report.txt",
		"pkg/notes.txt", "unrelated/report.txt",
	}, nil)
	pkg := filepath.Join(root, "pkg")
	if got := paths.children[root]; !slices.Equal(got, []string{pkg}) {
		t.Fatalf("filtered roots = %v, want only %s", got, pkg)
	}
	want := []string{filepath.Join(pkg, "a"), filepath.Join(pkg, "z")}
	if got := paths.children[pkg]; !slices.Equal(got, want) {
		t.Fatalf("filtered directories = %v, want %v", got, want)
	}
	leaf := filepath.Join(pkg, "z", "Report.txt")
	if dir, exists := paths.entries[leaf]; !exists || dir || !slices.Equal(paths.children[want[1]], []string{leaf}) {
		t.Fatalf("duplicate or incorrectly typed match: %v", paths.entries)
	}
}

func TestExplorerFilterRestoresOutline(t *testing.T) {
	hs := compactExplorerHarness(t)
	a, tt := hs.a, hs.tt
	tt.SetSize(640, 444)
	for i := range 55 {
		path := hs.path(fmt.Sprintf("note-%02d.txt", i))
		if err := os.WriteFile(path, []byte("note\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	a.tree.Refresh()
	a.indexRead.Invalidate()
	hs.until("all the notes in the Explorer", func() bool { return a.files.Rows() >= 60 })
	mixed := hs.path("mixed")
	a.files.Open.Add(mixed)
	hs.settle()
	rowFor := func(path string) int {
		for i := range a.files.Rows() {
			if a.files.Item(i) == path {
				return i
			}
		}
		t.Fatalf("no Explorer row for %q", path)
		return -1
	}
	before := hs.path("note-37.txt")
	a.fileRow = rowFor(before)
	a.files.List.ScrollTo(a.fileRow, s.Start)
	hs.settle()
	first, last := a.files.List.Visible()
	bounds, ok := tt.Find("note-37.txt")
	if !ok || first == 0 || a.explorerChoice() != before {
		t.Fatalf("fixture was not scrolled and selected, visible %d–%d, selection %q", first, last, a.explorerChoice())
	}
	opened := slices.Sorted(slices.Values(a.files.Open.Keys()))

	if err := tt.Click(a.withKey(locales.CmdViewFilterExplorer(), "view.filterExplorer")); err != nil {
		t.Fatal(err)
	}
	hs.settle()
	if !tt.Focused(locales.ExplorerFilterFiles()) {
		t.Fatal("the filter icon did not focus the field")
	}
	tt.Type("example app")
	hs.until("the filtered App.java row", func() bool { return tt.HasText("App.java") })
	leaf := hs.path(packageChain + "/App.java")
	if a.files.Rows() != 2 || explorerDepth(a, leaf) != 1 || !tt.HasText(packageChain) {
		t.Fatalf("the filter lost the compact chain: %q", tt.Texts())
	}
	a.rememberTabs()
	if !slices.Equal(a.window.Expanded, []string{"mixed"}) {
		t.Fatalf("the temporary expansion was persisted: %v", a.window.Expanded)
	}
	r, ok := tt.Find("App.java")
	if !ok {
		t.Fatal("no filtered file row")
	}
	tt.ClickCount(r.Center(), 1)
	if tab := a.activeTab(); tab == nil || tab.path() != leaf || !tab.transient {
		t.Fatal("single-clicking a match did not preview it")
	}
	tt.ClickCount(r.Center(), 2)
	hs.settle()
	if tab := a.activeTab(); tab == nil || tab.path() != leaf || tab.transient {
		t.Fatal("double-clicking a match did not keep its tab")
	}
	a.run("view.filterExplorer")
	hs.settle()
	hs.key(0, ui.KeyEscape)
	gotFirst, gotLast := a.files.List.Visible()
	gotBounds, ok := tt.Find("note-37.txt")
	if a.filter.previous != nil || a.filter.query != "" || !slices.Equal(slices.Sorted(slices.Values(a.files.Open.Keys())), opened) ||
		a.explorerChoice() != before || gotFirst != first || gotLast != last || !ok || gotBounds != bounds {
		t.Fatalf("restore: open=%v choice=%q visible=%d–%d bounds=%v, want %v %q %d–%d %v",
			slices.Sorted(slices.Values(a.files.Open.Keys())), a.explorerChoice(), gotFirst, gotLast, gotBounds, opened, before, first, last, bounds)
	}

	a.run("view.filterExplorer")
	hs.settle()
	tt.Type("no-such-entry")
	hs.until("the empty filter", func() bool { return tt.HasText(locales.ExplorerNoFilterMatches()) })
	if err := tt.Click(locales.ExplorerClearFilter()); err != nil {
		t.Fatal(err)
	}
	hs.settle()
	if a.filter.previous != nil || a.explorerChoice() != before {
		t.Fatal("the clear button did not restore the selection")
	}
}
