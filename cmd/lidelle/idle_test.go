package main

import (
	"bytes"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"
)

func TestNativeCaretSettlesAndResumesEditing(t *testing.T) {
	hs, d := editHarness(t, "caret.txt", "hello")
	a, tt := hs.a, hs.tt
	tt.Advance(caretIdle)
	tt.Key(0, ui.KeyEnd)
	visible := bytes.Clone(tt.Image().Pix)
	before := a.builds
	tt.Advance(caretPhase + 40*time.Millisecond)
	if bytes.Equal(visible, tt.Image().Pix) || a.builds != before {
		t.Fatal("caret blink should repaint without remounting the editor")
	}
	tt.Advance(caretIdle)
	if !bytes.Equal(visible, tt.Image().Pix) || a.builds != before {
		t.Fatal("the idle caret should remain visible without remounting")
	}
	tt.Type("x")
	visible = bytes.Clone(tt.Image().Pix)
	tt.Advance(caretPhase + 40*time.Millisecond)
	if bytes.Equal(visible, tt.Image().Pix) || !strings.Contains(d.buf.String(), "x") {
		t.Fatalf("typing did not restore the caret blink: text %q", d.buf.String())
	}
}

func TestPagedCaretSettlesAndRestarts(t *testing.T) {
	hs := newHarness(t, true)
	hs.a.settings.AutoSave = false
	path := hs.path("events.log")
	if err := os.WriteFile(path, []byte(strings.Repeat("event with content\n", 40_000)), 0o600); err != nil {
		t.Fatal(err)
	}
	hs.a.openFile(path, true)
	hs.settle()
	d := hs.a.activeEditor()
	if d == nil || d.paged == nil || !d.area.Focused() {
		t.Fatal("the paged text area did not take keyboard focus")
	}

	hs.tt.Type("x")
	hs.tt.Advance(2 * caretIdle)
	before := hs.tt.Stats()
	hs.tt.Advance(5 * time.Second)
	if frames := hs.tt.Stats().Frames - before.Frames; frames != 0 {
		t.Fatalf("the idle caret drew %d frames", frames)
	}

	hs.tt.Type("y")
	hs.tt.Advance(100 * time.Millisecond)
	before = hs.tt.Stats()
	hs.tt.Advance(caretPhase)
	if hs.tt.Stats().Frames == before.Frames {
		t.Fatal("the caret did not resume blinking after input")
	}
}

func TestLastDocumentViewReleasesEditorMemory(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	path := hs.path("main.go")
	a.openFile(path, true)
	hs.settle()
	a.openFileToSide(path)
	hs.settle()
	ed := a.activeEditor()
	d := ed.document
	ed.edit([2]int{}, textEdit{0, 0, "// edited\n"})
	a.find.doc, a.find.matches = d.id, [][2]int{{0, 1}}
	a.dropTab(a.activeTab())
	if d.buf.Len() == 0 || len(d.hist.undo) == 0 || len(d.views) != 1 {
		t.Fatal("closing one split released the shared buffer or undo")
	}
	a.dropTab(a.activeTab())
	if d.buf.Len() != 0 || d.savedSnap.Len() != 0 || len(d.hist.undo) != 0 || d.hist.snap.Len() != 0 ||
		d.hl != nil || d.typist != nil || len(a.find.matches) != 0 || len(a.docs) != 0 {
		t.Fatal("the last tab retained document state")
	}
}

func TestLanguageServerRetiresAndRestartsAfterIdle(t *testing.T) {
	t.Setenv("LIDELLE_FAKE_LSP", "1")
	old := lspIdleTimeout
	lspIdleTimeout = 100 * time.Millisecond
	t.Cleanup(func() { lspIdleTimeout = old })
	hs := newHarness(t, false)
	fakeServers(hs, map[string]string{"idle": os.Args[0]})
	a := hs.a
	path := hs.path("live.idle")
	if err := os.WriteFile(path, []byte("fine\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	key := serverKey(a.root, "fake.idle")
	ready := func() bool {
		client := serverOf(key).live()
		return client != nil && client.IsOpen(serverURI(path))
	}
	a.openFile(path, true)
	hs.until("the first language server", ready)
	first := serverOf(key)
	client := first.live()
	a.openFileToSide(path)
	a.dropTab(a.activeTab())
	lspServers.Lock()
	armed := first.idle != nil
	lspServers.Unlock()
	if armed || !client.IsOpen(serverURI(path)) {
		t.Fatal("a server with another open view entered idle")
	}
	a.dropTab(a.activeTab())
	select {
	case <-client.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("the idle language server did not exit")
	}
	a.openFile(path, true)
	hs.until("the restarted language server", ready)
	if next := serverOf(key); next == first || next.live() == client {
		t.Fatal("reopen did not start a fresh language server")
	}
}

func TestImageViewportUpgradesAndReleasesBitmap(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	const width, height = 2600, 2000
	path := hs.path("large.png")
	writePNG(t, path, width, height)
	a.openFile(path, true)
	v := a.activeViewer()
	hs.until("the viewport thumbnail", func() bool { return v.src != nil })
	w, h := v.src.(*ui.Bitmap).Size()
	if w >= width || h >= height || float32(w) > 2*v.paneW || float32(h) > 2*v.paneH {
		t.Fatalf("thumbnail is %d×%d for %v×%v viewport", w, h, v.paneW, v.paneH)
	}
	v.zoom = 1
	hs.until("the full-size bitmap", func() bool { w, _ := v.src.(*ui.Bitmap).Size(); return w == width })
	a.openFile(hs.path("main.go"), true)
	hs.settle()
	if v.src != nil || v.cancelLoad != nil {
		t.Fatal("hidden image kept its bitmap or decode request")
	}
	a.openFile(path, true)
	hs.until("the visible bitmap", func() bool { return v.src != nil })
	if v.zoom != 1 {
		t.Fatal("reopening the image lost its zoom")
	}
}

func TestDiffStatReusesUnchangedWorkTreeText(t *testing.T) {
	hs := newHarness(t, false)
	path := hs.path("changed.txt")
	if err := os.WriteFile(path, []byte("real\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	side := diffSide{text: "cached", ok: true, stamp: stampOf(info)}
	if err := readDiffWork(path, &side); err != nil || side.text != "cached" {
		t.Fatalf("unchanged reader = %q, %v", side.text, err)
	}
	if err := os.WriteFile(path, []byte("changed bytes\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := readDiffWork(path, &side); err != nil || side.text != "changed bytes\n" {
		t.Fatalf("changed reader = %q, %v", side.text, err)
	}
}
