package main

import (
	"slices"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestOfflineSyntaxSharedAcrossColumns(t *testing.T) {
	h, d := editHarness(t, "outline.go", "package main\n\ntype (\n\tÉlément struct{}\n)\n\nfunc incomplete(\n")
	_, names := h.a.symbolsOf(d)
	if !slices.Contains(names, "Élément") || len(d.offlineDiagnostics()) == 0 {
		t.Fatalf("partial Go analysis: names %q, diagnostics %v", names, d.offlineDiagnostics())
	}
	job := d.offlineSyntax.job
	h.a.run("view.splitRight")
	h.settle()
	other := h.a.activeEditor()
	_, otherNames := h.a.symbolsOf(other)
	if d == other || d.document != other.document || d.offlineSyntax.job != job || !slices.Equal(names, otherNames) {
		t.Fatalf("split analysis: names %q and %q", names, otherNames)
	}
	d.edit(d.sel, textEdit{0, d.buf.Len(), "package main\nfunc updated() {}\n"})
	_, names = h.a.symbolsOf(other)
	if !slices.Contains(names, "updated") || slices.Contains(names, "Élément") || len(d.offlineDiagnostics()) != 0 || d.offlineSyntax.job == job {
		t.Fatalf("revised analysis: names %q, diagnostics %v", names, d.offlineDiagnostics())
	}
	h.a.dropTab(h.a.activeTab())
	if d.offlineSyntax.job == nil {
		t.Fatal("closing a split discarded its shared analysis")
	}
	h.a.dropTab(h.a.activeTab())
	if d.offlineSyntax.job != nil {
		t.Fatal("closing the last split retained the analysis")
	}
}

func TestOfflineJSONDiagnosticsAndEscapedSymbol(t *testing.T) {
	h, d := editHarness(t, "broken.json", "{\n  \"\\u00e9\": [\n    \"🎈\", ?\n  ]\n}\n")
	syms, _ := h.a.symbolsOf(d)
	if len(syms) != 1 || syms[0].Name != "é" || len(h.a.foldRangesNow(d.document)) == 0 {
		t.Fatalf("JSON recovery: symbols %+v, folds %v", syms, d.foldScan.ranges)
	}
	if ds := d.offlineDiagnostics(); len(ds) != 1 || ds[0].Range.Start != (position{Line: 2, Character: 10}) {
		t.Fatalf("UTF-16 diagnostics: %+v", ds)
	}
	h.a.showProblems()
	if problems := h.a.pluginPick.items; len(problems) != 1 || !strings.HasSuffix(problems[0].Description, "broken.json:3") {
		t.Fatalf("Problems did not show the JSON error: %+v", problems)
	}
	h.a.closePluginPicker(-1)
	h.a.goToSymbol(d, syms[0])
	h.settle()
	if got := d.buf.Slice(d.sel[0], d.sel[1]); got != `\u00e9` {
		t.Fatalf("selected %q instead of the literal key spelling", got)
	}
}

func TestOfflineJSONFormatOnSavePreservesSelectionAndUndo(t *testing.T) {
	const old = "{\"tag\":\"🎈\",\"next\":[1,2]}\n"
	const formatted = "{\n  \"tag\": \"🎈\",\n  \"next\": [\n    1,\n    2\n  ]\n}\n"
	h, d := editHarness(t, "format.json", "{}\n")
	h.a.settings.FormatOnSave = map[string]bool{"json": true}
	start := utf8.RuneCountInString(old[:strings.Index(old, "next")])
	d.edit([2]int{start, start + len("next")}, textEdit{0, d.buf.Len(), old})
	if got := saveAndRead(t, h, d); got != formatted {
		t.Fatalf("saved %q, want %q", got, formatted)
	}
	if got := d.buf.Slice(d.sel[0], d.sel[1]); got != "next" {
		t.Fatalf("format moved the selection to %q", got)
	}
	if !d.undo() || d.buf.String() != old {
		t.Fatalf("undo formatting returned %q", d.buf.String())
	}
}

func TestOfflineGoFormatOnSave(t *testing.T) {
	const old = "package main\nfunc f(){println(\"🎈\")}\n"
	const formatted = "package main\n\nfunc f() { println(\"🎈\") }\n"
	h, d := editHarness(t, "format.go", "package main\n")
	h.a.settings.FormatOnSave = map[string]bool{"go": true}
	start := utf8.RuneCountInString(old[:strings.Index(old, "println")])
	d.edit([2]int{start, start + len("println")}, textEdit{0, d.buf.Len(), old})
	if got := saveAndRead(t, h, d); got != formatted {
		t.Fatalf("saved %q, want %q", got, formatted)
	}
	if got := d.buf.Slice(d.sel[0], d.sel[1]); got != "println" {
		t.Fatalf("format changed the Go selection to %q", got)
	}
	if !d.undo() || d.buf.String() != old {
		t.Fatalf("undo formatting returned %q", d.buf.String())
	}
}
