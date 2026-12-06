package main

import (
	"context"
	"io"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/kernel/text"
	"lidelle/internal/pagedtext"
)

func TestPagedLineWidthsFollowTabSize(t *testing.T) {
	old := tabCols.Load()
	t.Cleanup(func() { tabCols.Store(old) })
	view := pagedEditor{}
	snap := ui.NewTextBuffer("a\tb").Snapshot()
	tabCols.Store(4)
	if got := view.lineColumns(snap, 0); got != 5 {
		t.Fatalf("first tab size gave %d columns", got)
	}
	tabCols.Store(8)
	if got := view.lineColumns(snap, 0); got != 9 {
		t.Fatalf("new tab size gave %d columns", got)
	}
}

func TestPagedLocalEligibilityKeepsJSONLinesTable(t *testing.T) {
	for _, path := range []string{"rows.jsonl", "rows.NDJSON"} {
		if pagesLocalText(path, maxOpenBytes) || !pagesLocalText(path, maxOpenBytes+1) {
			t.Fatalf("%s must keep the table through the read limit and page above it", path)
		}
	}
	if pagesLocalText("events.log", pagedtext.Threshold-1) || !pagesLocalText("events.log", pagedtext.Threshold) {
		t.Fatal("ordinary text did not switch at the paging threshold")
	}
}

func TestPagedEditorLongJSONLine(t *testing.T) {
	hs := newHarness(t, true)
	path := hs.path("one-line.json")
	data := `{"body":"` + strings.Repeat("x", pagedtext.Threshold) + `"}`
	if err := os.WriteFile(path, []byte(data), 0o600); err != nil {
		t.Fatal(err)
	}
	hs.a.openFile(path, true)
	hs.settle()
	d := hs.a.activeEditor()
	if d.paged == nil || d.longLine != 0 {
		t.Fatal("long line could not open in the paged editor")
	}
	d.goToLine(1, pagedtext.Threshold)
	step(hs.tt)
	if s := d.pageView; s.sel[1] != pagedtext.Threshold-1 || s.buf.Len() > viewportBytes {
		t.Fatalf("selection %v in %d-rune viewport", s.sel, s.buf.Len())
	}
}

func TestPagedPromotionKeepsPendingNativeEdit(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	a.settings.AutoSave = false
	path := hs.path("large.log")
	data := strings.Repeat("record with content\n", 30_000)
	if err := os.WriteFile(path, []byte(data), 0o600); err != nil {
		t.Fatal(err)
	}
	a.openFile(path, true)
	hs.settle()
	d := a.activeEditor()
	model := d.paged
	a.loadFullBuffer()
	// MyGo writes the viewport buffer before the next build observes it.
	d.pageView.buf.Replace(0, 0, "X")
	deadline := time.Now().Add(time.Second)
	for d.pagedLoad != nil && time.Now().Before(deadline) {
		a.drain()
		time.Sleep(time.Millisecond)
	}
	if d.pagedLoad != nil || d.paged != model {
		t.Fatal("a stale promotion replaced the pending edit")
	}
	window, err := model.ReadWindow(t.Context(), 0, 20)
	if err != nil || !strings.HasPrefix(window.Text, "Xrecord") || !d.dirty() {
		t.Fatalf("pending edit was discarded: %q, %v", window.Text, err)
	}
}

func TestPagedEditorKeepsCaretAfterCRLF(t *testing.T) {
	hs := newHarness(t, true)
	path := hs.path("crlf.log")
	data := strings.Repeat("event\r\n", 80_000)
	if err := os.WriteFile(path, []byte(data), 0o600); err != nil {
		t.Fatal(err)
	}
	hs.a.openFile(path, true)
	hs.settle()
	d := hs.a.activeEditor()
	d.goToLine(2, 2)
	step(hs.tt)
	hs.tt.Type("X")
	step(hs.tt)
	hs.tt.Type("Y")
	step(hs.tt)
	want := "event\neXYvent\n"
	if got := d.pageView.window.Text[:len(want)]; got != want {
		t.Fatalf("consecutive edits = %q, want %q", got, want)
	}
}

func TestPagedEditorSharedEditUndoAndSave(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	a.settings.AutoSave = false
	path := hs.path("pages.log")
	const rows = 60_000
	data := strings.Repeat("first event\r\n", rows) + "last\r\n"
	if err := os.WriteFile(path, []byte(data), 0o640); err != nil {
		t.Fatal(err)
	}
	a.openFile(path, true)
	hs.settle()
	first := a.activeEditor()
	if first.paged == nil || first.pageView == nil || first.pageView.buf.Len() > viewportBytes || first.buf.Len() != 0 {
		t.Fatal("large local file was not opened as a bounded viewport")
	}
	first.goToLine(rows+1, 5)
	step(hs.tt)
	hs.tt.Type("!")
	step(hs.tt)
	if !first.dirty() {
		t.Fatal("typing in the viewport did not change the document")
	}
	a.splitRight()
	step(hs.tt)
	second := a.activeEditor()
	if first == second || first.paged != second.paged || first.pageView.buf == second.pageView.buf {
		t.Fatal("split did not share the model with its own viewport")
	}
	readTail := func(want string) {
		t.Helper()
		r, _, err := second.paged.OpenReader(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		defer r.Close()
		if _, err := r.Seek(-int64(len(want)), io.SeekEnd); err != nil {
			t.Fatal(err)
		}
		got, err := io.ReadAll(r)
		if err != nil || string(got) != want {
			t.Fatalf("tail = %q, %v, want %q", got, err, want)
		}
	}
	readTail("last!\r\n")
	if !second.undo() || second.dirty() {
		t.Fatal("undo in a split did not restore original revision")
	}
	readTail("last\r\n")
	if !first.redo() || !second.dirty() {
		t.Fatal("redo did not restore the shared edit")
	}
	a.saveDoc(second.document, nil)
	hs.settle()
	saved, err := os.ReadFile(path)
	if err != nil || !strings.HasSuffix(string(saved), "last!\r\n") || second.dirty() {
		t.Fatalf("atomic save or dirty state failed: %v", err)
	}
	for _, tab := range a.editorTabs() {
		a.dropTab(tab)
	}
	if second.paged != nil || len(a.docs) != 0 {
		t.Fatal("closing the last split retained the paging model")
	}
}

func TestPagedHiddenSplitKeepsSelectionAndCanPromote(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	a.settings.AutoSave = false
	path := hs.path("large.txt")
	const line = "a repeated ordinary line with more text\n"
	data := strings.Repeat(line, 18_000)
	if err := os.WriteFile(path, []byte(data), 0o600); err != nil {
		t.Fatal(err)
	}
	a.openFile(path, true)
	hs.settle()
	leftCol, left := a.column(), a.activeEditor()
	left.goToLine(10_001, 2)
	step(hs.tt)
	if want := int64(10_000*len(line) + 1); left.pageView.sel != [2]int64{want, want} {
		t.Fatalf("unexpected goto selection %v", left.pageView.sel)
	}
	old := left.pageView.sel
	a.splitRight()
	hs.settle()
	right := a.activeEditor()
	a.activate(leftCol, 0, true)
	a.openFile(hs.path("README.md"), true)
	hs.settle()
	edit := pagedtext.Edit{Span: text.Span{}, Text: "new\n"}
	if changed, err := right.applyPagedEdits([]pagedtext.Edit{edit}); !changed || err != nil {
		t.Fatalf("split edit = %v, %v", changed, err)
	}
	a.activate(leftCol, 0, true)
	hs.settle()
	if want := [2]int64{old[0] + 4, old[1] + 4}; left.pageView.sel != want {
		t.Fatalf("hidden split selection = %v, want %v", left.pageView.sel, want)
	}
	a.run("file.loadFullBuffer")
	hs.until("promoted", func() bool { return left.paged == nil })
	if got := left.buf.String(); got != "new\n"+data || !left.dirty() {
		t.Fatal("promotion lost edited text or dirty state")
	}
}
