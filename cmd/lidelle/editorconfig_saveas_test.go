package main

import (
	"errors"
	"os"
	"testing"
)

func TestEditorConfigSaveAsFailureLeavesDraftDirty(t *testing.T) {
	hs := newHarness(t, false)
	enableEditorConfig(t, hs, "root=true\n[target.txt]\ncharset=latin1\n")
	const original = "UTF-8 source 🦊\n"
	from, target := hs.path("original.txt"), hs.path("target.txt")
	putEditorConfigFile(t, from, []byte(original))
	d := openEditorConfigFile(t, hs, "original.txt")
	if d.dirty() {
		t.Fatal("the freshly opened source is dirty")
	}
	fails := hs.a.fails
	hs.a.saveDocAs(d.document, target)
	hs.settle()
	if hs.a.fails != fails+1 || d.path != target || !d.dirty() || d.stamp != nil || d.buf.String() != original {
		t.Fatalf("failed Save As left path %q, dirty %t, saved stamp %v, text %q", d.path, d.dirty(), d.stamp, d.buf.String())
	}
	if _, err := os.Stat(target); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("target was present after failed Save As: %v", err)
	}
	if data, err := os.ReadFile(from); err != nil || string(data) != original {
		t.Fatalf("source after failed Save As = %q, %v", data, err)
	}
	d.edit([2]int{}, textEdit{0, 0, "Draft: "})
	if !d.undo() || d.buf.String() != original || !d.dirty() {
		t.Fatal("undo treated the old source as a save of the new target")
	}
}
