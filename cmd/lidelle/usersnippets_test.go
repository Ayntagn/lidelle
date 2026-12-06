package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/fileio"
)

func writeWave2BFile(t testing.TB, path, text string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestLocalSnippetsLanguageAndWorkspaceOrder(t *testing.T) {
	first, second, user := t.TempDir(), t.TempDir(), t.TempDir()
	workspace := filepath.Join(first, ".lidelle", "snippets")
	personal := filepath.Join(user, "snippets")
	for _, f := range []struct{ path, name string }{
		{filepath.Join(workspace, "go.jsonc"), "project one"},
		{filepath.Join(workspace, "global.jsonc"), "project common"},
		{filepath.Join(second, ".lidelle", "snippets", "go.jsonc"), "project two"},
		{filepath.Join(personal, "go.jsonc"), "user go"},
		{filepath.Join(personal, "global.jsonc"), "user common"},
	} {
		writeWave2BFile(t, f.path, fmt.Sprintf("{// same prefix in every source\n%q:{\"prefix\":[\"same\"],\"body\":[\"line 1\",\"line 2\"]},\n}", f.name))
	}
	writeWave2BFile(t, filepath.Join(workspace, "python.jsonc"), "not JSON")
	failed := func(scope snippetSource, name string, err error) {
		t.Errorf("unexpected read of %s %s: %v", scope.label(wave2bText()), name, err)
	}
	for _, tt := range []struct {
		root string
		want []string
	}{
		{first, []string{"project one", "project common", "user go", "user common"}},
		{second, []string{"project two", "user go", "user common"}},
		{"/ssh:example:/src", []string{"user go", "user common"}},
	} {
		var got []string
		for _, s := range localSnippets(tt.root, user, "go", failed) {
			got = append(got, s.name)
			if s.prefix != "same" || s.body != "line 1\nline 2" {
				t.Errorf("decoded snippet %+v", s)
			}
		}
		if !slices.Equal(got, tt.want) {
			t.Errorf("%s snippets = %v, want %v", tt.root, got, tt.want)
		}
	}
	writeWave2BFile(t, filepath.Join(workspace, "go.jsonc"), `{"edited":{"body":"changed"}}`)
	if got := localSnippets(first, user, "go", failed); len(got) == 0 || got[0].body != "changed" {
		t.Fatal("reopening used old snippets")
	}
}

func TestLocalSnippetsBoundsAndMalformedSources(t *testing.T) {
	root, user := t.TempDir(), t.TempDir()
	workspace := filepath.Join(root, ".lidelle", "snippets")
	writeWave2BFile(t, filepath.Join(root, ".lidelle", "outside.jsonc"), `{"unexpected":{"body":"other file"}}`)
	writeWave2BFile(t, filepath.Join(workspace, "go.jsonc"), "{bad")
	writeWave2BFile(t, filepath.Join(workspace, "global.jsonc"), strings.Repeat(" ", maxSnippetFile+1))
	writeWave2BFile(t, filepath.Join(user, "snippets", "global.jsonc"), `{"kept":{"body":"ok"}}`)
	var reports []string
	got := localSnippets(root, user, "go", func(scope snippetSource, name string, err error) {
		if scope != snippetWorkspace || err == nil || name == "global.jsonc" && !errors.Is(err, fileio.ErrTooLarge) {
			t.Errorf("incorrect error source: %v %s %v", scope, name, err)
		}
		reports = append(reports, name)
	})
	if len(got) != 1 || got[0].source != snippetUser || !slices.Equal(reports, []string{"go.jsonc", "global.jsonc"}) {
		t.Fatalf("valid snippets = %+v, reports = %q", got, reports)
	}
	got = localSnippets(root, "", "../outside", func(snippetSource, string, error) {})
	if len(got) != 0 {
		t.Fatalf("language identifier escaped the snippet folder: %+v", got)
	}
	var many strings.Builder
	many.WriteString("{")
	for i := range maxFileSnippets + 1 {
		fmt.Fprintf(&many, "%q:{\"body\":\"x\"},", fmt.Sprintf("snippet%03d", i))
	}
	many.WriteString("}")
	writeWave2BFile(t, filepath.Join(workspace, "go.jsonc"), many.String())
	got = localSnippets(root, "", "go", func(snippetSource, string, error) {})
	if len(got) != maxFileSnippets {
		t.Fatalf("loaded %d snippets from one file", len(got))
	}
}

func TestUserSnippetPickerUsesSourcesAndUndo(t *testing.T) {
	dir := t.TempDir()
	reads := wave2bTestData(t, dir)
	hs, d := editHarness(t, "snippet-test.go", "")
	a := hs.a
	t.Cleanup(a.closeWave2BResources)
	withPlugins(hs, map[string]map[string]string{"test-snippet": {
		"plugin.json": `{"name":"test-snippet","contributes":{"snippets":[{"language":"go","path":"go.jsonc"}]}}`,
		"go.jsonc":    `{"plugin":{"prefix":"same","body":"plugin result"}}`,
	}})
	writeWave2BFile(t, hs.path(".lidelle/snippets/go.jsonc"), `{"workspace":{"prefix":"same","body":"Call(${1:old}, $1)$0"}}`)
	writeWave2BFile(t, filepath.Join(dir, "snippets", "go.jsonc"), "{bad")
	writeWave2BFile(t, filepath.Join(dir, "snippets", "global.jsonc"), `{"personal":{"prefix":"same","body":"user result"}}`)
	hs.settle()
	if *reads != 0 {
		t.Fatal("opening a Go file read local snippets")
	}
	a.run("sel.insertSnippet")
	text := wave2bText()
	items := a.pluginPick.items
	if len(items) != 3 || *reads != 1 {
		t.Fatalf("picker items = %+v, attempts = %d", items, *reads)
	}
	for i, source := range []string{text.SnippetWorkspace, text.SnippetUser, text.SnippetPlugin} {
		if items[i].Label != "same" || !strings.HasPrefix(items[i].Description, source+" · ") {
			t.Errorf("row %d = %+v, want %s", i, items[i], source)
		}
	}
	if len(a.notes) == 0 || !strings.Contains(a.notes[0].message, text.SnippetUser) ||
		!strings.Contains(a.notes[0].message, "go.jsonc") {
		t.Fatalf("malformed personal snippets: %+v", a.notes)
	}
	hs.settle()
	hs.key(0, ui.KeyEnter)
	expectText(t, d, "Call(old, old)")
	expectSnippet(t, d, 1, "old")
	if a.pluginPick.items != nil || a.pluginPick.results != nil || a.pluginPick.done != nil || wave2bStates[a] != nil {
		t.Fatal("choosing a snippet retained the picker")
	}
	hs.key(ui.Cmd, ui.KeyZ)
	expectText(t, d, "")

	a.run("sel.insertSnippet")
	hs.settle()
	hs.key(0, ui.KeyEnter)
	hs.insert("新")
	expectText(t, d, "Call(新, 新)")
	hs.key(0, ui.KeyTab)
	if d.snippet != nil || d.sel[0] != d.sel[1] || d.sel[0] != len([]rune("Call(新, 新)")) {
		t.Fatalf("$0 left selection %v or an active snippet", d.sel)
	}
	a.run("sel.insertSnippet")
	hs.settle()
	hs.key(0, ui.KeyEscape)
	if a.pluginPick.open || wave2bStates[a] != nil || *reads != 3 {
		t.Fatal("canceling the snippet picker did not release the fresh read")
	}
}
