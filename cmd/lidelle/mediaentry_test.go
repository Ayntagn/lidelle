package main

import (
	"os"
	"testing"
)

func TestExplicitHexFollowsRenameAndReopens(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	path := hs.path("value.txt")
	if err := os.WriteFile(path, []byte("hello"), 0o600); err != nil {
		t.Fatal(err)
	}
	a.openFile(path, true)
	hs.until("text source", func() bool { return a.activeEditor() != nil && !a.activeEditor().unread() })
	a.run("file.openAsHex")
	hs.until("Hex source", func() bool {
		return a.activeViewer() != nil && a.activeViewer().hex != nil && a.activeViewer().hex.file != nil
	})
	to := hs.path("renamed.txt")
	if err := os.Rename(path, to); err != nil {
		t.Fatal(err)
	}
	a.renamed(path, to)
	hs.until("renamed Hex source", func() bool {
		v := a.activeViewer()
		return v != nil && v.path == to && v.hex != nil && v.hex.file != nil
	})
	a.run("file.close")
	a.run("file.reopenClosed")
	hs.until("reopened Hex source", func() bool {
		v := a.activeViewer()
		return v != nil && v.rawHex && v.path == to && v.hex.file != nil
	})
	if len(a.column().tabs) != 2 {
		t.Fatal("the Hex and text tabs no longer coexist")
	}
}
