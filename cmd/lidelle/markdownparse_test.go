package main

import (
	"strings"
	"testing"
	"unicode/utf8"

	"github.com/egoist/mygo/ui"
)

func TestMarkdownRevisionSharesReadingAndLiveTree(t *testing.T) {
	doc := newDocument(1, "note.md", "> [!NOTE] **Title**\n> Body 中文\n\n- [ ] Test\n", nil)
	p := doc.markdownAtRevision(doc.buf.Snapshot(), false)
	_, _, reading := p.readingTree()
	if reading != p.liveTree() || p != doc.markdownAtRevision(doc.buf.Snapshot(), false) {
		t.Fatal("Reading and Live Preview did not share the revision's tree")
	}
	for range 2 {
		blocks := p.projectReading(doc.path, "", nil, &markdownCache{})
		if got := blocks[0].title; got != "Title" {
			t.Fatalf("projecting Reading changed the tree's callout: %q", got)
		}
	}
	doc.buf.Replace(0, 0, "Edited\n")
	if doc.markdownAtRevision(doc.buf.Snapshot(), false) == p {
		t.Fatal("edited text retained the old tree")
	}
}

func TestMarkdownTaskRejectsStaleReadingClick(t *testing.T) {
	h, d := editHarness(t, "tasks.md", "- [ ] one\n- [ ] two\n")
	h.a.setPreview(d, true)
	v := d.preview
	h.until("Reading preview", func() bool { return v.loaded })
	version := v.version
	d.edit(d.sel, textEdit{0, 0, "- [ ] new\n"})
	h.a.toggleReadingTask(v, 0, version)
	if strings.Contains(d.buf.String(), "[x]") {
		t.Fatal("stale preview changed a checkbox")
	}
	h.until("updated Reading preview", func() bool { return v.version == d.buf.Version() })
	h.a.toggleReadingTask(v, 0, v.version)
	if got := d.buf.String(); !strings.HasPrefix(got, "- [x] new\n") {
		t.Fatalf("current task was not checked: %q", got)
	}
	undone := d.undo()
	if got := d.buf.String(); !undone || !strings.HasPrefix(got, "- [ ] new\n") {
		t.Fatalf("single undo did not restore the task: %q", got)
	}
}

func TestMarkdownSparseRuneCoordinates(t *testing.T) {
	text := strings.Repeat("文a🎈", 90)
	runeAt := markdownRuneOffsets([]byte(text))
	for i := range len(text) + 1 {
		boundary := i
		for boundary < len(text) && !utf8.RuneStart(text[boundary]) {
			boundary--
		}
		if got, want := runeAt(i), utf8.RuneCountInString(text[:boundary]); got != want {
			t.Fatalf("byte %d mapped to rune %d, want %d", i, got, want)
		}
	}
}

func TestMarkdownReadingTaskUndoShortcut(t *testing.T) {
	const unchecked = "- [ ] Check the berth\n"
	const checked = "- [x] Check the berth\n"
	h, source := editHarness(t, "tasks.md", unchecked)
	h.a.previewToSide()
	h.settle()
	preview := h.a.cols[1].tab().ed.preview
	h.until("Reading preview", func() bool { return preview.loaded })
	task, ok := h.tt.Find("Check the berth")
	if !ok {
		t.Fatal("task not shown in Reading")
	}
	h.tt.ClickAt(task.X-h.a.settings.FontSize*1.3, task.Y+task.H/2)
	h.settle()
	if got := source.buf.String(); got != checked {
		t.Fatalf("checking the rendered task wrote %q", got)
	}
	h.tt.Key(ui.Cmd, ui.KeyZ)
	h.settle()
	if got := source.buf.String(); got != unchecked || preview.previewEditor() == nil {
		t.Fatalf("preview undo wrote %q or closed Reading", got)
	}
	h.tt.Key(ui.Cmd|ui.Shift, ui.KeyZ)
	h.settle()
	if got := source.buf.String(); got != checked || preview.previewEditor() == nil {
		t.Fatalf("preview redo wrote %q or closed Reading", got)
	}
}
