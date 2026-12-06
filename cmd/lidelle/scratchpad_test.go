package main

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/egoist/mygo/ui"
)

func wave2bTestData(t testing.TB, dir string) *int {
	t.Helper()
	old := wave2bDataDir
	reads := new(int)
	wave2bDataDir = func() (string, error) {
		*reads++
		return dir, nil
	}
	t.Cleanup(func() { wave2bDataDir = old })
	return reads
}

func TestScratchpadShortcutSaveAndReopenAcrossProjects(t *testing.T) {
	dataDir := filepath.Join(t.TempDir(), "user data")
	reads := wave2bTestData(t, dataDir)
	hs, d := editHarness(t, "scratchpad-test.txt", "unsaved here")
	a := hs.a
	a.settings.AutoSave = false
	t.Cleanup(a.closeWave2BResources)
	if *reads != 0 || wave2bStates[a] != nil {
		t.Fatal("read scratchpad or kept overlay state during ordinary file open")
	}
	hs.insert("Editor ")
	hs.key(ui.Cmd|ui.Shift|ui.Alt, ui.KeyN)
	s := a.scratchpad()
	if s == nil || *reads != 1 {
		t.Fatalf("shortcut opened %v with %d user data reads", s, *reads)
	}
	hs.tt.Type("草稿 🌱")
	hs.key(0, ui.KeyEnter)
	hs.tt.Type("下書き")
	hs.settle()
	want := "草稿 🌱\n下書き"
	if s.text != want {
		t.Fatalf("multiline input = %q, want %q", s.text, want)
	}
	hs.key(ui.Cmd, ui.KeyZ)
	if s.text == want {
		t.Fatal("scratchpad did not take Undo")
	}
	hs.key(ui.Cmd|ui.Shift, ui.KeyZ)
	hs.key(ui.Cmd, ui.KeyS)
	path := filepath.Join(dataDir, "scratchpad.txt")
	if body, err := os.ReadFile(path); err != nil || string(body) != want {
		t.Fatalf("saved draft = %q, %v", body, err)
	}
	// The native Save menu also targets the front editor of text.
	hs.tt.Type("!")
	hs.settle()
	a.run("file.save")
	if body, err := os.ReadFile(path); err != nil || string(body) != want+"!" {
		t.Fatalf("menu save draft = %q, %v", body, err)
	}
	if body, err := os.ReadFile(d.path); err != nil || string(body) != "unsaved here" {
		t.Fatalf("scratchpad saved the underlying editor too: %q, %v", body, err)
	}
	hs.key(0, ui.KeyEscape)
	if a.scratchpad() != nil || s.store != nil || s.text != "" || s.saved != "" || wave2bStates[a] != nil {
		t.Fatal("closing retained scratchpad data")
	}
	other := newHarness(t, false)
	t.Cleanup(other.a.closeWave2BResources)
	other.a.run(cmdScratchpad)
	if got := other.a.scratchpad(); got == nil || got.text != want+"!" {
		t.Fatalf("another project did not open the shared text: %+v", got)
	}
}

func TestScratchpadCloseRetriesAfterWriteFailure(t *testing.T) {
	root := filepath.Join(t.TempDir(), "blocked")
	wave2bTestData(t, root)
	hs := newHarness(t, true)
	a := hs.a
	t.Cleanup(func() {
		if a.scratchpad() != nil {
			a.releaseScratchpad()
		}
	})
	a.run(cmdScratchpad)
	hs.settle()
	hs.tt.Type("Keep me")
	hs.settle()
	if err := os.WriteFile(root, []byte("file in place of a directory"), 0o600); err != nil {
		t.Fatal(err)
	}
	hs.key(0, ui.KeyEscape)
	s := a.scratchpad()
	if s == nil || s.text != "Keep me" || s.failure == "" {
		t.Fatalf("failed close lost the draft or error: %+v", s)
	}
	if err := os.Remove(root); err != nil {
		t.Fatal(err)
	}
	hs.key(0, ui.KeyEscape)
	if body, err := os.ReadFile(filepath.Join(root, "scratchpad.txt")); err != nil || string(body) != "Keep me" || a.scratchpad() != nil {
		t.Fatalf("close retry left %q, %v, open %v", body, err, a.scratchpad() != nil)
	}
}

func TestScratchpadVetoesCloseAndQuitOnConflict(t *testing.T) {
	dir := t.TempDir()
	wave2bTestData(t, dir)
	path := filepath.Join(dir, "scratchpad.txt")
	f, tabs, tt := railFixture(t, workspaceFixture(t), workspaceFixture(t))
	f.m.frames = []*frame{f}
	a, b := tabs[0].a, tabs[1].a
	t.Cleanup(func() {
		if a.scratchpad() != nil {
			a.releaseScratchpad()
		}
	})
	a.run(cmdScratchpad)
	a.scratchpad().text = "local edits"
	b.run(cmdScratchpad)
	if b.scratchpad() != nil || len(b.notes) != 1 || b.notes[0].message != wave2bText().ScratchpadOpenElsewhere {
		t.Fatalf("second writer opened or lacked feedback: %+v", b.notes)
	}
	if err := os.WriteFile(path, []byte("external"), 0o600); err != nil {
		t.Fatal(err)
	}
	if f.beforeClose() || f.m.beforeQuit() || f.life != lifeOpen || f.m.life != lifeOpen {
		t.Fatal("closing would discard a conflicted draft")
	}
	s := a.scratchpad()
	if s == nil || s.text != "local edits" || s.failure != wave2bText().ScratchpadChanged {
		t.Fatalf("draft after conflict: %+v", s)
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	step(tt)
	if !f.m.beforeQuit() {
		t.Fatal("quit did not allow the recovered draft to save")
	}
	a.closeWave2BResources()
	if data, err := os.ReadFile(path); err != nil || string(data) != "local edits" {
		t.Fatalf("quit flush = %q, %v", data, err)
	}
	if s.store != nil || wave2bStates[a] != nil {
		t.Fatal("quit retained the draft")
	}
}

func init() {
	galleryStates = append(galleryStates, struct {
		name string
		set  func(*harness)
	}{"scratchpad", func(hs *harness) {
		wave2bTestData(hs.t, hs.t.TempDir())
		hs.a.run(cmdScratchpad)
		hs.a.scratchpad().text = "Release notes\n\nCheck keyboard shortcuts and file previews."
		hs.t.Cleanup(hs.a.closeWave2BResources)
	}})
}
