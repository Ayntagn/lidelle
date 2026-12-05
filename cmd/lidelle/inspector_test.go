package main

import (
	"os"
	"slices"
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/lsp"
	"lidelle/internal/pagedtext"
	"lidelle/locales"
)

func TestInspectorFiltersLiveOutlineAndJumps(t *testing.T) {
	src := "package main\n\ntype Person struct {\n\tName string\n}\n\nfunc Other() {}\n"
	h, d := editHarness(t, "person.go", src)
	a := h.a
	if _, visible := h.tt.Find(locales.Inspector()); a.inspector != nil || visible {
		t.Fatal("the Inspector is built on startup")
	}
	a.run("view.inspector")
	h.settle()
	if !h.tt.HasText("Person") || !h.tt.HasText("Name") || !h.tt.HasText("Other") {
		t.Fatalf("Go outline absent: %q", h.tt.Texts())
	}
	clickFeature(t, h, locales.InspectorFilter())
	h.tt.Type("Name")
	h.settle()
	if !h.tt.HasText("Person") || !h.tt.HasText("Name") || h.tt.HasText("Other") {
		t.Fatalf("filter lost the matching field and its parent: %q", h.tt.Texts())
	}
	clickFeature(t, h, "Name")
	first := strings.Index(src, "Name")
	expectSel(t, d, first, first+len("Name"))
	h.tt.Type("Handle")
	h.settle()
	if !h.tt.HasText(locales.InspectorNoMatches()) || a.inspector.key.version != d.buf.Version() {
		t.Fatal("outline was not refreshed after editing")
	}
	a.run("view.inspector")
	h.settle()
	if _, visible := h.tt.Find(locales.Inspector()); a.inspector != nil || visible {
		t.Fatal("closing the Inspector kept its state or controls")
	}
}

func TestInspectorDisplaysMarkdownAndJSONHierarchies(t *testing.T) {
	for _, tc := range []struct{ path, source string }{
		{"note.md", "# Parent\n\n## **Child**\n"},
		{"values.json", "{\n  \"Parent\": {\n    \"Child\": 1\n  }\n}\n"},
	} {
		t.Run(tc.path, func(t *testing.T) {
			h, _ := editHarness(t, tc.path, tc.source)
			h.a.toggleInspector()
			h.settle()
			syms := h.a.inspector.data.symbols
			if len(syms) < 2 || syms[0].Name != "Parent" || syms[1].Name != "Child" || syms[1].Depth <= syms[0].Depth {
				t.Fatalf("%s outline hierarchy: %+v", tc.path, syms)
			}
		})
	}
}

func TestInspectorProjectsLSPUnicodeRanges(t *testing.T) {
	snap := ui.NewTextBuffer("🌸 func Thing()\n").Snapshot()
	uri := "file:///thing.go"
	syms := projectDocumentSymbols(snap, uri, []lsp.DocumentSymbol{
		{Name: "Thing", Kind: 12, Selection: &lsp.Range{Start: lsp.Position{Character: 8}, End: lsp.Position{Character: 13}},
			Children: []lsp.DocumentSymbol{{Name: "Child", Selection: &lsp.Range{}}}},
		{Name: "Other", Location: &lsp.Location{URI: "file:///other.go"}},
	}, nil, 0)
	if len(syms) != 2 || syms[0].Col != 7 || syms[0].EndCol != 12 || syms[1].Depth != 1 {
		t.Fatalf("LSP projection: %+v", syms)
	}
	if got := filterInspectorOutline(syms, "child"); !slices.Equal(got, []int{0, 1}) {
		t.Fatalf("child filter omitted ancestor: %v", got)
	}
}

func TestInspectorReadsSymbolsFromTheRunningLanguageServer(t *testing.T) {
	h := withFakeServer(t)
	source := "declare Last\n\nnothing\n"
	path := h.path("symbols.fake")
	if err := os.WriteFile(path, []byte(source), 0o600); err != nil {
		t.Fatal(err)
	}
	h.a.openFile(path, true)
	serverUp(h)
	h.a.toggleInspector()
	h.settle()
	clickFeature(t, h, "Last")
	expectSel(t, h.a.activeEditor(), len("declare "), len("declare Last"))
}

func TestGoMenuNavigatesMethodsAndDiagnostics(t *testing.T) {
	h := withFakeServer(t)
	source := "declare First\nbad\n\ndeclare Last\n   bad\n"
	path := h.path("navigation.fake")
	if err := os.WriteFile(path, []byte(source), 0o600); err != nil {
		t.Fatal(err)
	}
	h.a.openFile(path, true)
	serverUp(h)
	h.settle()
	d := h.a.activeEditor()
	first, last := strings.Index(source, "First"), strings.Index(source, "Last")
	firstProblem, lastProblem := strings.Index(source, "bad"), strings.LastIndex(source, "bad")
	for _, step := range []struct {
		id string
		at int
	}{
		{"go.nextMethod", first}, {"go.nextMethod", last}, {"go.nextMethod", last}, {"go.prevMethod", first},
		{"go.nextProblem", firstProblem}, {"go.nextProblem", lastProblem}, {"go.nextProblem", firstProblem},
		{"go.prevProblem", lastProblem},
	} {
		h.a.run(step.id)
		h.settle()
		expectSel(t, d, step.at, step.at)
	}
}

func TestWorkspaceSymbolPickerJumpsAcrossFiles(t *testing.T) {
	h := withFakeServer(t)
	for name, source := range map[string]string{"other.fake": "declare First\n", "symbol.fake": "declare Wanted\n"} {
		if err := os.WriteFile(h.path(name), []byte(source), 0o600); err != nil {
			t.Fatal(err)
		}
		h.a.openFile(h.path(name), true)
		h.settle()
	}
	serverUp(h)
	h.a.openFile(h.path("other.fake"), true)
	h.settle()
	h.a.run("go.workspaceSymbol")
	if h.a.prompt == nil {
		t.Fatal("Search Workspace Symbols did not open a query")
	}
	if message := h.a.prompt.done("Wanted"); message != "" {
		t.Fatal(message)
	}
	h.a.prompt = nil
	h.settle()
	clickFeature(t, h, "Wanted")
	d := h.a.activeEditor()
	if d.path != h.path("symbol.fake") {
		t.Fatalf("chose the wrong file: %q", d.path)
	}
	expectSel(t, d, 8, 8)
}

func TestInspectorShowsFullAndPagedFileMetadata(t *testing.T) {
	h, _ := editHarness(t, "sample.txt", "\uFEFFfirst word\r\n最後\r\n")
	a := h.a
	a.toggleInspector()
	h.settle()
	clickFeature(t, h, locales.InspectorFileInfo())
	for _, label := range []string{locales.InspectorFull(), "UTF-8 with BOM", "CRLF", locales.InspectorWords(), locales.InspectorBytes()} {
		if !h.tt.HasText(label) {
			t.Fatalf("missing file info %q: %q", label, h.tt.Texts())
		}
	}
	full := a.inspector.data
	if !full.hasDisk || !full.hasTextCounts || full.count.words != 3 || full.count.lines != 3 ||
		full.count.characters != len([]rune("first word\n最後\n")) ||
		full.count.bytes != int64(len("first word\n最後\n")) {
		t.Fatalf("full buffer metadata: %+v", full)
	}
	content := strings.Repeat("a b\r\n", pagedtext.Threshold/5+1)
	path := h.path("large.txt")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	a.openFile(path, true)
	h.settle()
	if !h.tt.HasText(locales.InspectorPaged()) || a.activeEditor().paged == nil {
		t.Fatal("large file did not show paged mode")
	}
	paged := a.inspector.data
	if !paged.hasTextCounts || paged.count.words != len(content)/5*2 || paged.count.lines != len(content)/5+1 ||
		paged.count.characters != len(content)/5*4 ||
		paged.count.bytes != int64(len(content)) {
		t.Fatalf("paged counts: %+v", paged)
	}
	clickFeature(t, h, locales.InspectorQuickHelp())
	if !h.tt.HasText(locales.CmdViewSplitRight()) || a.inspector.cancel != nil {
		t.Fatal("Quick Help did not release file reads and show shortcuts")
	}
}
