package main

import (
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/keymap"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

func chooseFeatureMenu(t *testing.T, h *harness, target string, items ...string) {
	t.Helper()
	if err := h.tt.RightClick(target); err != nil {
		t.Fatal(err)
	}
	h.settle()
	if err := h.tt.ChooseMenuItem(items...); err != nil {
		t.Fatal(err)
	}
	h.settle()
}

func chooseFeatureTabMenu(t *testing.T, h *harness, name, item string) {
	t.Helper()
	r, ok := h.tt.Find(locales.CloseName(name))
	if !ok {
		t.Fatalf("no tab for %q", name)
	}
	h.tt.RightClickAt(r.X-8, r.Y+r.H/2)
	h.settle()
	if err := h.tt.ChooseMenuItem(item); err != nil {
		t.Fatal(err)
	}
	h.settle()
}

func clickFeature(t *testing.T, h *harness, label string) {
	t.Helper()
	if err := h.tt.Click(label); err != nil {
		t.Fatal(err)
	}
	h.settle()
}

func TestRecentTabSwitcherUsesFocusOrderAcrossPanes(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	for _, path := range []string{"main.go", "README.md", "go.mod"} {
		a.openFile(h.path(path), true)
		h.settle()
	}
	left := a.column()
	main, readme, mod := left.tabs[0], left.tabs[1], left.tabs[2]
	a.run("view.moveTabSplitRight")
	h.settle()
	a.focusKeptTab(main)
	h.settle()
	m := a.menu(false, func(id string, _ *mygo.Window) { a.run(id) })
	next := barItem(t, m, "Go", locales.CmdGoMRUNext())
	h.tt.HoldModifiers(ui.Ctrl)
	next.Click(next, nil)
	h.settle()
	if s := a.tabSwitch; s == nil || s.tabs[s.selected] != mod || a.activeTab() != main {
		t.Fatal("MRU did not select the last-focused tab in the other pane")
	}
	h.key(ui.Ctrl, ui.KeyTab)
	if s := a.tabSwitch; s == nil || s.tabs[s.selected] != readme {
		t.Fatal("holding Control and pressing Tab did not continue the cycle")
	}
	h.key(ui.Ctrl|ui.Shift, ui.KeyTab)
	if s := a.tabSwitch; s == nil || s.tabs[s.selected] != mod {
		t.Fatal("reverse cycling did not use the same tab order")
	}
	h.tt.HoldModifiers(0)
	h.settle()
	if a.tabSwitch != nil || a.activeTab() != mod || a.column() == left {
		t.Fatal("releasing Control did not open the highlighted tab")
	}
	a.run("go.mruNext")
	h.settle()
	h.key(0, ui.KeyEscape)
	if a.tabSwitch != nil || a.activeTab() != mod {
		t.Fatal("Escape changed tabs or left the picker open")
	}
}

func TestWorkbenchShortcutsShowAndRebindAcrossSurfaces(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	find := func(id, lang string) command {
		t.Helper()
		for _, cmd := range a.commandsIn(locales.In(lang)) {
			if cmd.id == id {
				return cmd
			}
		}
		t.Fatalf("missing command %q", id)
		return command{}
	}
	cmd := find("view.inspector", "en")
	m := a.menu(false, func(string, *mygo.Window) {})
	if got := barItem(t, m, "View", cmd.label).Accelerator; got != cmd.accel || got == "" {
		t.Fatalf("menu accelerator %q for %s", got, cmd.id)
	}
	var err error
	a.keys, err = keymap.Parse([]byte(`[{"key":"alt+cmd+i","command":"-view.inspector"},{"key":"ctrl+cmd+i","command":"view.inspector"}]`))
	if err != nil {
		t.Fatal(err)
	}
	a.hints, a.palette = nil, nil
	m = a.menu(false, func(id string, _ *mygo.Window) { a.run(id) })
	st := keymap.Stroke{Mods: ui.Ctrl | ui.Super, Key: ui.KeyI}
	if got := barItem(t, m, "View", cmd.label).Accelerator; got != st.Accel() {
		t.Fatalf("menu did not display the new accelerator: %q", got)
	}
	rows := (&keysPane{w: &prefsWindow{m: &lidelle{keys: a.keys}}}).rows(a)
	entries := a.paletteEntries()
	for _, id := range []string{"view.inspector", "go.tab9", "view.focusDown", "sel.lineBelow", "view.zoomPane"} {
		i := slices.IndexFunc(rows, func(r keyRow) bool { return r.cmd.id == id })
		if i < 0 || len(rows[i].keys) == 0 || len(rows[i].others) > 0 {
			t.Fatalf("missing or conflicting Settings shortcut for %s", id)
		}
		for _, lang := range []string{"en", "zh-Hans"} {
			label := find(id, lang).label
			hits := paletteMatches(entries, label)
			if !slices.ContainsFunc(hits, func(hit workspace.Match) bool { return entries[hit.Index].id == id }) {
				t.Fatalf("no palette match for %q", label)
			}
		}
	}
	h.key(ui.Ctrl|ui.Super, ui.KeyI)
	if a.inspector == nil {
		t.Fatal("rebound Inspector shortcut did not run")
	}
}

func TestGoToTabNumberSelectsTheNinthTab(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	for range 10 {
		a.newFile()
	}
	h.settle()
	ninth := a.column().tabs[8]
	m := a.menu(false, func(id string, _ *mygo.Window) { a.run(id) })
	item := barItem(t, m, "Go", locales.MenuGoToTab(), locales.CmdGoTabNumber("9"))
	item.Click(item, nil)
	h.settle()
	if a.activeTab() != ninth || item.Accelerator != "CmdOrCtrl+9" {
		t.Fatal("Go to Tab 9 did not activate the ninth tab")
	}
}

func TestExplorerAndTabContextActions(t *testing.T) {
	h := newHarness(t, true)
	a := h.a
	chooseFeatureMenu(t, h, "main.go", locales.ExplorerDuplicate())
	if name := h.path("main copy.go"); !onDisk(name) || a.explorerChoice() != name {
		t.Fatalf("duplicate not created or revealed: %q", a.explorerChoice())
	}
	chooseFeatureMenu(t, h, "main copy.go", locales.CopyRelativePath())
	if got := h.tt.Clipboard(); got != "main copy.go" {
		t.Fatalf("relative path %q", got)
	}
	chooseFeatureMenu(t, h, "main copy.go", revealLabel())
	if !slices.Contains(h.h.revealed, h.path("main copy.go")) {
		t.Fatal("Reveal did not ask the file manager to show the duplicate")
	}
	for _, name := range []string{"main.go", "README.md", "go.mod"} {
		a.openFile(h.path(name), true)
		h.settle()
	}
	a.window.SidebarClosed = true
	h.settle()
	chooseFeatureTabMenu(t, h, "README.md", locales.TabCloseRight())
	if len(a.column().tabs) != 2 || a.activeTab().name() != "README.md" {
		t.Fatal("tab menu did not close the tab to its right")
	}
	a.run("view.togglePinTab")
	h.settle()
	chooseFeatureTabMenu(t, h, "README.md", locales.TabCloseSaved())
	if len(a.column().tabs) != 1 || !a.activeTab().pinned {
		t.Fatal("Close Saved Tabs did not keep the pinned tab")
	}
	chooseFeatureTabMenu(t, h, "README.md", locales.CmdViewSplitDown())
	if shape(a) != "[{AB}]" {
		t.Fatal("tab menu did not split below")
	}
	a.openFileIn(a.column(), len(a.column().tabs), h.path("internal/a/a.go"), true)
	h.settle()
	a.run("view.revealExplorer")
	h.settle()
	if a.explorerChoice() != h.path("internal/a/a.go") {
		t.Fatal("Reveal Active File did not select the file")
	}
	a.run("view.collapseExplorer")
	h.settle()
	if a.files.Open.Len() != 0 {
		t.Fatal("Collapse All left open directories")
	}
}

func TestRecentProjectSwitcherFiltersAndOpens(t *testing.T) {
	onOS(t, "linux")
	h := newHarness(t, true)
	a := h.a
	dir := t.TempDir()
	target := filepath.Join(dir, "feature-project")
	if err := os.Mkdir(target, 0o755); err != nil {
		t.Fatal(err)
	}
	a.settings.AddRecent(dir)
	a.settings.AddRecent(target)
	h.key(ui.Ctrl|ui.Shift, ui.KeyR)
	if !a.recents.open {
		t.Fatal("recent-project shortcut did not open the picker")
	}
	h.tt.Type("featurepro")
	h.settle()
	if len(a.recents.results) != 1 || a.recents.dirs[a.recents.results[0].Index] != target {
		t.Fatalf("recent projects did not filter to the requested directory: %v", a.recents.results)
	}
	h.key(0, ui.KeyEnter)
	if a.root != target || a.recents.open || a.recents.dirs != nil {
		t.Fatalf("recent project did not open or picker retained state: %q", a.root)
	}
}
