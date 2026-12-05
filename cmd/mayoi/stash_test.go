package main

import (
	"os"
	"strings"
	"testing"
)

func TestStashPopAndDrop(t *testing.T) {
	hs := newHarness(t, true)
	hs.gitRepo()
	a := hs.a
	os.WriteFile(hs.path("main.go"), []byte("package main\n\nfunc main() {}\n"), 0o644)
	os.WriteFile(hs.path("notes.txt"), []byte("hi\n"), 0o644)
	a.run("view.scm")
	hs.settleGit()
	a.run("git.stash")
	if a.prompt == nil || !a.prompt.optional {
		t.Fatalf("stash did not ask for a message: %+v", a.prompt)
	}
	if msg := a.prompt.done("wip"); msg != "" {
		t.Fatal(msg)
	}
	a.prompt = nil
	hs.settleGit()
	if g := a.groupEntries(); len(g[groupChanges]) != 0 || len(g[groupUntracked]) != 1 {
		t.Fatalf("groups after stashing %v", g)
	}
	if len(a.git.stashes) != 1 || a.git.stashes[0].Message != "wip" {
		t.Fatalf("stashes %+v", a.git.stashes)
	}
	if !hs.tt.HasText("Changes stashed") || !hs.tt.HasText("Pop") {
		t.Fatalf("no toast to pop with: %q", hs.tt.Texts())
	}
	a.repository().popStash(a.git.stashes[0].Hash)
	hs.settleGit()
	if g := a.groupEntries(); len(g[groupChanges]) != 1 || len(a.git.stashes) != 0 {
		t.Fatalf("after popping: %v, %+v", g, a.git.stashes)
	}

	// An unnamed stash, of the untracked file too, shows in Stashes….
	a.run("git.stashUntracked")
	a.prompt.done("")
	a.prompt = nil
	hs.settleGit()
	if n := a.changeCount(); n != 0 || len(a.git.stashes) != 1 {
		t.Fatalf("%d changes, stashes %+v", n, a.git.stashes)
	}
	a.run("git.stashes")
	hs.settle()
	if !a.stashes.open || !hs.tt.HasText(a.git.stashes[0].Message) {
		t.Fatalf("no stash in the box: %q", hs.tt.Texts())
	}
	a.stashes.open = false
	// Dropping asks first.
	a.repository().dropStash(a.git.stashes[0])
	if a.confirm == nil || !a.confirm.danger {
		t.Fatalf("drop did not ask: %+v", a.confirm)
	}
	hs.settleGit()
	if len(a.git.stashes) != 1 {
		t.Fatal("dropped before asked")
	}
	a.confirm.run()
	a.confirm = nil
	hs.settleGit()
	if len(a.git.stashes) != 0 {
		t.Fatalf("stashes after dropping %+v", a.git.stashes)
	}
}

func TestStashPickerApplyKeepsStashAndBlameShowsCommit(t *testing.T) {
	hs := newHarness(t, true)
	hs.gitRepo()
	a := hs.a
	hs.settleGit()
	a.openFile(hs.path("main.go"), true)
	hs.settle()
	a.run("git.copyBlameHash")
	hs.settle()
	hash := hs.tt.Clipboard()
	if len(hash) < 40 || strings.Contains(hash, " ") {
		t.Fatalf("Copy Commit Hash wrote %q", hash)
	}
	a.run("git.blameCommit")
	hs.settle()
	if tab := a.activeTab(); tab.diff == nil || tab.diff.commit == nil || tab.diff.commit.key() != hash {
		t.Fatal("Show Commit for Current Line did not open the correct commit")
	}

	change := []byte("package main\n\n// Reapply this line.\n")
	if err := os.WriteFile(hs.path("main.go"), change, 0o644); err != nil {
		t.Fatal(err)
	}
	a.gitChanged()
	hs.settleGit()
	a.run("git.stash")
	if a.prompt == nil {
		t.Fatal("Stash did not request a message")
	}
	if message := a.prompt.done("apply from picker"); message != "" {
		t.Fatal(message)
	}
	a.prompt = nil
	hs.settleGit()
	a.run("git.stashes")
	hs.settle()
	clickFeature(t, hs, "Apply")
	hs.settleGit()
	if data, err := os.ReadFile(hs.path("main.go")); err != nil || string(data) != string(change) || len(a.git.stashes) != 1 {
		t.Fatalf("Apply did not restore the working file and retain the stash: %q, %v", data, err)
	}
}
