package main

import (
	"context"
	"errors"
	"os"
	"slices"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/keymap"
	"lidelle/locales"
)

type quickLookCall struct {
	ctx  context.Context
	argv []string
	done chan error
}

func fakeQuickLook(t *testing.T, a *app) <-chan quickLookCall {
	t.Helper()
	calls, stop := make(chan quickLookCall, 8), make(chan struct{})
	old := launchQuickLook
	launchQuickLook = func(ctx context.Context, exe string, args ...string) (func() error, error) {
		call := quickLookCall{ctx, append([]string{exe}, args...), make(chan error, 1)}
		calls <- call
		return func() error {
			select {
			case err := <-call.done:
				return err
			case <-stop:
				return nil
			}
		}, nil
	}
	t.Cleanup(func() {
		a.closeQuickLook()
		close(stop)
		launchQuickLook = old
	})
	return calls
}

func awaitQuickLook(t *testing.T, calls <-chan quickLookCall, path string) quickLookCall {
	t.Helper()
	select {
	case call := <-calls:
		if !slices.Equal(call.argv, []string{"/usr/bin/qlmanage", "-p", path}) {
			t.Fatalf("Quick Look argv = %q", call.argv)
		}
		return call
	case <-time.After(5 * time.Second):
		t.Fatal("Quick Look did not start")
		return quickLookCall{}
	}
}

func awaitQuickLookCancel(t *testing.T, call quickLookCall) {
	t.Helper()
	select {
	case <-call.ctx.Done():
	case <-time.After(5 * time.Second):
		t.Fatal("Quick Look was not canceled")
	}
}

func quickLookRunning(a *app) bool {
	quickLookRuns.Lock()
	defer quickLookRuns.Unlock()
	return quickLookRuns.active[a] != nil
}

func TestQuickLookExplorerSpaceMenuAndRebind(t *testing.T) {
	hs := newHarness(t, true)
	a, tt := hs.a, hs.tt
	calls := fakeQuickLook(t, a)
	file := "a 文件.txt"
	if err := os.WriteFile(hs.path(file), []byte("text"), 0o600); err != nil {
		t.Fatal(err)
	}
	a.tree.Load(a.root)
	hs.until("new file row", func() bool { _, ok := tt.Find(file); return ok })
	if quickLookRunning(a) {
		t.Fatal("browsing a file started Quick Look")
	}
	chooseFeatureMenu(t, hs, file, wave2bText().QuickLook)
	first := awaitQuickLook(t, calls, hs.path(file))
	mustClick(t, hs, 0, file)
	hs.key(0, ui.KeySpace)
	awaitQuickLookCancel(t, first)
	select {
	case <-calls:
		t.Fatal("replacement started before the previous child was reaped")
	default:
	}
	first.done <- context.Canceled
	second := awaitQuickLook(t, calls, hs.path(file))
	a.park()
	awaitQuickLookCancel(t, second)
	second.done <- context.Canceled
	hs.until("reaped previews", func() bool { return !quickLookRunning(a) })

	var err error
	a.keys, err = keymap.Parse([]byte(`[
		{"key":"space","command":"-explorer.quickLook"},
		{"key":"f9","command":"explorer.quickLook","when":"filesExplorerFocus"}
	]`))
	if err != nil {
		t.Fatal(err)
	}
	a.focusFiles = true
	hs.settle()
	hs.key(0, ui.KeySpace)
	if quickLookRunning(a) {
		t.Fatal("removed Space shortcut still started Quick Look")
	}
	hs.key(0, ui.KeyF9)
	rebound := awaitQuickLook(t, calls, hs.path(file))
	rebound.done <- nil
	hs.until("reaped rebound preview", func() bool { return !quickLookRunning(a) })
}

func TestQuickLookLeavesRenameFilterAndMultiSelectionAlone(t *testing.T) {
	hs := newHarness(t, false)
	a, tt := hs.a, hs.tt
	fakeQuickLook(t, a)
	startTreeRename(t, hs, "main.go")
	tt.TypeKey(0, ui.KeySpace, " ")
	hs.settle()
	if a.treeRename == nil || a.treeRename.draft != " .go" {
		t.Fatalf("rename did not receive Space: %+v", a.treeRename)
	}
	hs.key(0, ui.KeyEscape)
	a.focusExplorerFilter()
	hs.settle()
	tt.Type("main")
	tt.TypeKey(0, ui.KeySpace, " ")
	hs.settle()
	if a.filter.query != "main " {
		t.Fatalf("filter did not receive Space: %q", a.filter.query)
	}
	hs.key(0, ui.KeyEscape)
	a.selectExplorerRow(a.explorerRowOf(hs.path("main.go")), 0)
	a.selectExplorerRow(a.explorerRowOf(hs.path("README.md")), ui.Cmd)
	a.focusFiles = true
	hs.settle()
	hs.key(0, ui.KeySpace)
	if quickLookRunning(a) || a.explorerSel.Len() != 2 {
		t.Fatalf("Space: preview running %v, selection %q", quickLookRunning(a), explorerSelected(hs))
	}
	a.run(cmdQuickLook)
	if len(a.notes) != 1 || a.notes[0].message != wave2bText().QuickLookSelect {
		t.Fatalf("multi-selection feedback = %+v", a.notes)
	}
}

func TestQuickLookReportsInvalidFiles(t *testing.T) {
	hs := newHarness(t, false)
	a := hs.a
	calls := fakeQuickLook(t, a)
	a.quickLookSelection("/ssh:example:/src/main.go")
	a.quickLookSelection(hs.path("web"))
	if notes := a.notes; len(notes) != 2 || notes[0].message != wave2bText().QuickLookRemote ||
		notes[1].message != wave2bText().QuickLookFolder {
		t.Fatalf("unsupported selection feedback = %+v", notes)
	}
	a.notes = nil
	a.quickLookSelection(hs.path("missing.txt"))
	hs.until("missing preview notice", func() bool {
		return hs.tt.HasText("Could not open missing.txt. Check that it is a readable local file.")
	})
	select {
	case <-calls:
		t.Fatal("invalid file reached the launcher")
	default:
	}
	a.quickLookSelection(hs.path("go.mod"))
	call := awaitQuickLook(t, calls, hs.path("go.mod"))
	call.done <- errors.New("preview failed")
	hs.until("failed preview notice", func() bool { return hs.tt.HasText("Quick Look could not preview go.mod.") })
}

func TestQuickLookEscapeFromExplorerReapsPreview(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	calls := fakeQuickLook(t, a)
	mustClick(t, hs, 0, "main.go")
	hs.key(0, ui.KeySpace)
	call := awaitQuickLook(t, calls, hs.path("main.go"))

	a.focusFiles = true
	hs.until("Explorer focus", func() bool { return a.keyFocus == placeExplorer })
	hs.key(0, ui.KeyEscape)
	awaitQuickLookCancel(t, call)
	call.done <- context.Canceled
	hs.until("reaped preview", func() bool { return !quickLookRunning(a) })
	if hs.tt.HasText("Quick Look could not preview main.go.") {
		t.Fatal("closing the preview displayed an error")
	}
}

func TestQuickLookCloseKeepsSCMFocus(t *testing.T) {
	hs := newHarness(t, false)
	a := hs.a
	hs.gitRepo()
	calls := fakeQuickLook(t, a)
	a.quickLookSelection(hs.path("main.go"))
	call := awaitQuickLook(t, calls, hs.path("main.go"))
	a.showSourceControl()
	hs.settle()
	clickFeature(t, hs, locales.ScmCommitMessage())
	call.done <- nil
	hs.until("preview reaped", func() bool { return !quickLookRunning(a) })
	hs.tt.Type("commit subject")
	hs.settle()
	if a.git.message != "commit subject" {
		t.Fatalf("SCM message after Quick Look closed = %q", a.git.message)
	}
}
