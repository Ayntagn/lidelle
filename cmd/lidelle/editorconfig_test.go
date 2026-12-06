package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"lidelle/internal/kernel/text"
	"lidelle/internal/pagedtext"
	"lidelle/internal/settings"
)

func putEditorConfigFile(t *testing.T, path string, data []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
}

func enableEditorConfig(t *testing.T, hs *harness, rules string) {
	t.Helper()
	putEditorConfigFile(t, hs.path(".editorconfig"), []byte(rules))
	hs.a.run(cmdEditorConfig)
	if !hs.a.editorConfigEnabled() {
		t.Fatal("the command did not enable the folder preference")
	}
}

func openEditorConfigFile(t *testing.T, hs *harness, name string) *editor {
	t.Helper()
	hs.a.openFile(hs.path(name), true)
	hs.settle()
	d := hs.a.activeEditor()
	if d == nil || d.unread() {
		t.Fatalf("open %q did not show a text editor", name)
	}
	return d
}

func TestEditorConfigSevenPropertiesRoundTrip(t *testing.T) {
	hs := newHarness(t, false)
	enableEditorConfig(t, hs, "root=true\n[*]\nindent_style=tab\nindent_size=4\ntab_width=3\n"+
		"end_of_line=cr\ncharset=utf-16le\ntrim_trailing_whitespace=true\ninsert_final_newline=true\n")
	name := "roundtrip.txt"
	original, err := encodeText([]byte("\t café🙂�\u00a0 \rline\t"), utf16LENoBOMText)
	if err != nil {
		t.Fatal(err)
	}
	putEditorConfigFile(t, hs.path(name), original)
	d := openEditorConfigFile(t, hs, name)
	if d.encoding != utf16LENoBOMText || d.ending != text.CR || d.dirty() || d.buf.String() != "\t café🙂�\u00a0 \nline\t" {
		t.Fatalf("open encoding/ending/text/dirty = %s/%v/%q/%v", d.encoding.label(), d.ending, d.buf.String(), d.dirty())
	}
	if s := d.indent; s.unit() != "\t " || s.cols() != 4 || s.tabWidth() != 3 || s.deeper(s.unit()) != "\t\t  " {
		t.Fatalf("indentation = %+v, unit %q, doubled %q", s, s.unit(), s.deeper(s.unit()))
	}
	if got := hs.a.editorFont(d).width("\t"); got != hs.a.font.charW*3 {
		t.Errorf("tab width = %g, expected three cells", got)
	}
	want, err := encodeText([]byte("\t café🙂�\rline\r"), utf16LENoBOMText)
	if err != nil {
		t.Fatal(err)
	}
	if saved := saveAndRead(t, hs, d); !bytes.Equal([]byte(saved), want) || d.dirty() || d.buf.String() != "\t café🙂�\nline\n" {
		t.Fatalf("saved %x; want %x, normalized editor %q, dirty %v", saved, want, d.buf.String(), d.dirty())
	}
}

func TestEditorConfigCharsetBytes(t *testing.T) {
	for _, tc := range []struct {
		charset string
		enc     *textEncoding
		body    string
	}{
		{"utf-8", nil, "公園🙂é�\n"},
		{"utf-8-bom", utf8BOMText, "公園🙂é�\n"},
		{"utf-16le", utf16LEText, "公園🙂é�\n"},
		{"utf-16be", utf16BEText, "公園🙂é�\n"},
		{"utf-16be", utf16BENoBOMText, "公園🙂é�\n"},
		{"latin1", latin1Text, "café\n"},
	} {
		t.Run(tc.charset+"/"+tc.enc.label(), func(t *testing.T) {
			raw, err := encodeText([]byte(tc.body), tc.enc)
			if err != nil {
				t.Fatal(err)
			}
			decoded, enc, ok := decodeEditorConfigText(raw, tc.charset)
			if !ok || enc != tc.enc || string(decoded) != tc.body {
				t.Fatalf("decoded %q, %s, %t", decoded, enc.label(), ok)
			}
			back, err := encodeText(decoded, enc)
			if err != nil || !bytes.Equal(back, raw) {
				t.Fatalf("round trip = %x, %v; want %x", back, err, raw)
			}
		})
	}
	for _, tc := range []struct {
		charset string
		bad     []byte
	}{
		{"utf-8", []byte{0xef, 0xbb, 0xbf, 'a'}},
		{"utf-8-bom", []byte{0xef, 0xbb, 0xbf, 0xff}},
		{"utf-16le", []byte{0xff, 0xfe, 0x00, 0xd8}}, // unpaired surrogate
		{"utf-16be", []byte{0xff, 0xfe, 'x', 0}},
	} {
		if _, _, ok := decodeEditorConfigText(tc.bad, tc.charset); ok {
			t.Errorf("%s accepted invalid or conflicting data %x", tc.charset, tc.bad)
		}
	}
}

func TestEditorConfigSaveAsAutoSaveAndFormat(t *testing.T) {
	hs := newHarness(t, false)
	a := hs.a
	a.settings.TrimTrailingWhitespace = true
	a.settings.FormatOnSave = map[string]bool{"json": true}
	enableEditorConfig(t, hs, "root=true\n[*]\ncharset=utf-8\nindent_style=space\nindent_size=2\n"+
		"[out/*.json]\ncharset=utf-8-bom\nend_of_line=crlf\nindent_size=6\ninsert_final_newline=false\n"+
		"[*.md]\ntrim_trailing_whitespace=false\ninsert_final_newline=false\n")
	putEditorConfigFile(t, hs.path("source.json"), []byte("{\"x\":1}\n"))
	d := openEditorConfigFile(t, hs, "source.json")
	if err := os.Mkdir(hs.path("out"), 0o755); err != nil {
		t.Fatal(err)
	}
	target := hs.path("out/new.json")
	a.saveDocAs(d.document, target)
	hs.until("Save As", func() bool { return d.path == target && d.sync == syncIdle })
	raw, err := os.ReadFile(target)
	if err != nil || string(raw) != "\ufeff{\r\n      \"x\": 1\r\n}" || d.indent.size != 6 || d.ending != text.CRLF {
		t.Fatalf("Save As = %q (%v), indent %+v, ending %v", raw, err, d.indent, d.ending)
	}
	putEditorConfigFile(t, hs.path("note.md"), []byte("paragraph  \n\n"))
	note := openEditorConfigFile(t, hs, "note.md")
	note.edit([2]int{}, textEdit{0, 0, "1. "})
	a.settings.AutoSave = true
	a.autoSaveDoc(note.document)
	if raw, err := os.ReadFile(note.path); err != nil || string(raw) != "1. paragraph  " || note.dirty() {
		t.Fatalf("auto save = %q (%v), dirty %v", raw, err, note.dirty())
	}
}

func TestEditorConfigEncodingFailureKeepsDiskAndDirtyBuffer(t *testing.T) {
	hs := newHarness(t, false)
	enableEditorConfig(t, hs, "root=true\n[*]\ncharset=latin1\nend_of_line=cr\n")
	putEditorConfigFile(t, hs.path("latin.txt"), []byte("caf\xe9\n"))
	d := openEditorConfigFile(t, hs, "latin.txt")
	d.edit([2]int{}, textEdit{0, 0, "🦊"})
	stamp := d.stamp
	var failure error
	hs.a.requestSave(d.document, saveWaiter{failed: func(err error) { failure = err }})
	data, err := os.ReadFile(d.path)
	if err != nil || string(data) != "caf\xe9\n" || failure == nil || !d.dirty() || d.ending != text.LF || d.stamp != stamp {
		t.Fatalf("failed write = %q (%v), save error %v, dirty %v, ending %v", data, err, failure, d.dirty(), d.ending)
	}
}

func TestEditorConfigDisabledAndPagedSkipLookup(t *testing.T) {
	hs := newHarness(t, false)
	a := hs.a
	// A configuration read would fail at both the open and the save.
	if err := os.Mkdir(hs.path(".editorconfig"), 0o755); err != nil {
		t.Fatal(err)
	}
	a.settings.EditorConfig = true // personal settings cannot opt a folder in.
	putEditorConfigFile(t, hs.path("plain.txt"), []byte("plain"))
	d := openEditorConfigFile(t, hs, "plain.txt")
	if saved := saveAndRead(t, hs, d); saved != "plain" || len(a.notes) != 0 || d.indent.configured {
		t.Fatalf("disabled project saved %q, notes %v, indent %+v", saved, a.notes, d.indent)
	}
	if err := a.folderPrefs.f.Set("editorConfig", []byte("true")); err != nil {
		t.Fatal(err)
	}
	log := strings.Repeat("a log line\n", pagedtext.Threshold/11+1)
	putEditorConfigFile(t, hs.path("large.log"), []byte(log))
	page := openEditorConfigFile(t, hs, "large.log")
	if page.paged == nil || page.indent.configured || len(a.notes) != 0 {
		t.Fatalf("paged open tested configuration: %v, %+v", a.notes, page.indent)
	}
	if saved := saveAndRead(t, hs, page); saved != log {
		t.Fatal("paged save changed the file")
	}
	var failure error
	a.requestSave(d.document, saveWaiter{failed: func(err error) { failure = err }})
	if failure == nil || !strings.Contains(failure.Error(), ".editorconfig") {
		t.Fatalf("expected the same unreadable configuration to fail on an opted-in full save, got %v", failure)
	}
}

func TestEditorConfigToggleAndPerDocumentTabs(t *testing.T) {
	hs := newHarness(t, false)
	enableEditorConfig(t, hs, "root=true\n[one.txt]\nindent_style=space\nindent_size=tab\ntab_width=3\n"+
		"[two.txt]\nindent_style=space\nindent_size=tab\ntab_width=7\n")
	for _, name := range []string{"one.txt", "two.txt"} {
		putEditorConfigFile(t, hs.path(name), []byte("\tα\n"))
	}
	one := openEditorConfigFile(t, hs, "one.txt")
	two := openEditorConfigFile(t, hs, "two.txt")
	if one.indent.cols() != 3 || two.indent.cols() != 7 || one.indent.columns("\tα") != 4 || two.indent.columns("\tα") != 8 {
		t.Fatalf("document columns one/two = %+v/%+v", one.indent, two.indent)
	}
	two.setIndentStyle(indentStyle{size: 5})
	saveAndRead(t, hs, two)
	if two.indent.cols() != 5 || two.indent.tabWidth() != 7 {
		t.Fatalf("manual indentation lost configured tab stop: %+v", two.indent)
	}
	hs.a.run(cmdEditorConfig)
	if one.indent.configured || two.indent.configured || two.indent.cols() != 5 || one.indent.tabStop != 0 || two.indent.tabStop != 0 {
		t.Fatalf("disabled one/two = %+v/%+v", one.indent, two.indent)
	}
	if f := settings.LoadFolder(hs.a.root); string(f.Raw("editorConfig")) != "false" {
		t.Fatalf("folder setting on disk = %s", f.Raw("editorConfig"))
	}
}

func TestEditorConfigHardTabsReachSoftStops(t *testing.T) {
	hs := newHarness(t, false)
	enableEditorConfig(t, hs, "root=true\n[*]\nindent_style=tab\nindent_size=4\ntab_width=8\n")
	putEditorConfigFile(t, hs.path("indent.txt"), nil)
	d := openEditorConfigFile(t, hs, "indent.txt")
	tab(d, false)
	if got := d.buf.String(); got != "    " {
		t.Fatalf("first indent = %q", got)
	}
	tab(d, false)
	if got := d.buf.String(); got != "\t" || d.indent.columns(got) != 8 {
		t.Fatalf("second indent = %q", got)
	}
	tab(d, true)
	if got := d.buf.String(); got != "    " {
		t.Fatalf("outdent = %q", got)
	}
	hs.a.settings.FormatOnSave = map[string]bool{"json": true}
	putEditorConfigFile(t, hs.path("nested.json"), []byte("{\"nested\":{\"value\":1}}"))
	nested := openEditorConfigFile(t, hs, "nested.json")
	if saved := saveAndRead(t, hs, nested); saved != "{\n    \"nested\": {\n\t\"value\": 1\n    }\n}" {
		t.Fatalf("nested formatter indentation = %q", saved)
	}
}

func TestEditorConfigDropsStaleLocalOpen(t *testing.T) {
	hs := newHarness(t, false)
	enableEditorConfig(t, hs, "root=true\n[*]\nindent_size=8\n")
	release, _ := blockLocalReads(t, hs.a)
	hs.a.openFile(hs.path("main.go"), true)
	d := hs.a.activeEditor()
	hs.a.root = hs.path("different-project")
	release()
	hs.settle()
	if d.indent.configured || d.buf.Len() != 0 || hs.a.localReads != 0 {
		t.Fatal("an open from the old project installed its text or configuration")
	}
}

func TestEditorConfigCRGutterHunks(t *testing.T) {
	hs := newHarness(t, false)
	git := hs.gitRepo()
	enableEditorConfig(t, hs, "root=true\n[changes.txt]\nend_of_line=cr\n")
	const base = "first\rold\rmiddle\rsecond\rtail\r"
	putEditorConfigFile(t, hs.path("changes.txt"), []byte(base))
	git("add", "changes.txt")
	git("commit", "-qm", "CR text")
	d := openEditorConfigFile(t, hs, "changes.txt")
	hs.until("gutter base for CR text", func() bool { return len(d.git.Base()) > 0 })
	if len(editorHunks(d)) != 0 || strings.Join(d.git.Base(), "\r") != base {
		t.Fatalf("clean CR text has change marks or a raw base: %v, %q", editorHunks(d), d.git.Base())
	}
	snap := d.buf.Snapshot()
	start1, end1 := snap.LineRange(1)
	start2, end2 := snap.LineRange(3)
	d.edit([2]int{start1, start1}, textEdit{start1, end1, "new"}, textEdit{start2, end2, "another"})
	hs.until("two gutter hunks", func() bool { return len(editorHunks(d)) == 2 })
	changes := editorHunks(d)
	hs.a.stageHunk(d, changes[0])
	hs.settleGit()
	if staged := git("show", ":changes.txt"); staged != "first\rnew\rmiddle\rsecond\rtail\r" {
		t.Fatalf("partially staged CR text = %q", staged)
	}
	hs.a.revertHunk(d, changes[1])
	if got := d.buf.String(); got != "first\nnew\nmiddle\nsecond\ntail\n" {
		t.Fatalf("gutter revert = %q", got)
	}
}
