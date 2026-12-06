package main

import (
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/lsp"
)

func TestQuickFixPickerAndUndo(t *testing.T) {
	onOS(t, "linux")
	hs := withWave2AServer(t, map[string]any{"quickFixes": true})
	a := hs.a
	const source = "🙂bad\nbad\n"
	d := openHover(hs, "fix.fake", source)
	hs.place(d, 4, 1) // reversed selection, with an emoji before it
	hs.key(ui.Ctrl, ui.KeyPeriod)
	hs.until("quick fixes listed", func() bool { return a.pluginPick.open })
	items := a.pluginPick.items
	if len(items) != 10 || items[0].Description != "Preferred" || items[1].Detail != "Needs a declaration" ||
		!strings.Contains(items[4].Detail, "command") || !strings.Contains(items[5].Detail, "another file") ||
		!strings.Contains(items[6].Detail, "file operation") || !strings.Contains(items[7].Detail, "changed") {
		t.Fatalf("quick fix list = %+v", items)
	}
	a.closePluginPicker(0)
	hs.settle()
	expectText(t, d, "🙂good\ngood\n")
	hs.key(ui.Cmd, ui.KeyZ)
	expectText(t, d, source)
	if quickFixes != nil || a.pluginPick.items != nil {
		t.Fatal("the completed picker retained state")
	}

	open := func() {
		t.Helper()
		a.run(cmdQuickFix)
		hs.until("quick fix command picker", func() bool { return a.pluginPick.open })
	}
	open()
	a.closePluginPicker(2)
	hs.until("resolved edit applied", func() bool { return d.buf.String() == "🙂resolved\nresolved\n" })
	hs.key(ui.Cmd, ui.KeyZ)
	expectText(t, d, source)
	for _, unapplicable := range []int{4, 8, 9} {
		open()
		a.closePluginPicker(unapplicable)
		hs.settle()
		expectText(t, d, source)
	}
	open()
	hs.key(0, ui.KeyEscape)
	if a.pluginPick.open || quickFixes != nil {
		t.Fatal("Escape left quick fix state")
	}
	expectText(t, d, source)
}

func TestQuickFixLateResponseAndShortcutScopes(t *testing.T) {
	hs := withWave2AServer(t, map[string]any{"quickFixes": true, "quickFixMode": "late"})
	a := hs.a
	d := openHover(hs, "fix.fake", "bad\n")
	hs.place(d, 1, 1)
	for _, place := range []keyPlace{placeExplorer, placeInput, placeTerminal, placeDiff, placeViewer} {
		a.runWave2ACommand(cmdQuickFix, place)
		if quickFixes != nil {
			t.Fatalf("quick fix ran from key scope %d", place)
		}
	}
	a.showQuickFix(d)
	holdLate(hs)
	hs.tt.Type("x")
	hs.settle()
	releaseLate(hs)
	if a.pluginPick.open || quickFixes != nil {
		t.Fatal("an outdated quick fix list appeared")
	}
	expectText(t, d, "bxad\n")
}

func TestQuickFixLateResolve(t *testing.T) {
	hs := withWave2AServer(t, map[string]any{"quickFixes": true, "quickFixMode": "lateResolve"})
	a := hs.a
	d := openHover(hs, "fix.fake", "bad\n")
	hs.place(d, 1, 1)
	a.showQuickFix(d)
	hs.until("quick fixes listed", func() bool { return a.pluginPick.open })
	a.closePluginPicker(2)
	holdLate(hs)
	hs.place(d, 2, 2)
	releaseLate(hs)
	expectText(t, d, "bad\n")
	if quickFixes != nil {
		t.Fatal("an old resolution retained callback state")
	}
}

func TestQuickFixReplyWaitsForNativeSelection(t *testing.T) {
	hs := withWave2AServer(t, map[string]any{"quickFixes": true})
	a := hs.a
	d := openHover(hs, "fix.fake", "bad\n")
	hs.place(d, 1, 1)
	s := a.lspRunningFor(d.document)
	q := &quickFixRequest{target: a.wave2aTarget(d, s, s.live()), uri: serverURI(d.path)}
	quickFixes = map[*app]*quickFixRequest{a: q}
	edits := []lsp.TextEdit{{Range: lsp.Range{End: lsp.Position{Character: 3}}, NewText: "resolved"}}
	// The background reply is ready just as native Right moves the caret.
	a.queueQuickFixReply(q, func() {
		a.applyQuickFix(q, quickFixChoice{edits: edits})
	})
	hs.key(0, ui.KeyRight)
	expectText(t, d, "bad\n")
	if d.sel != [2]int{2, 2} || quickFixes != nil {
		t.Fatalf("new selection %v, request still active %v", d.sel, quickFixes != nil)
	}
}
