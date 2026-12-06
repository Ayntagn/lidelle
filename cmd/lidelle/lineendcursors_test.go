package main

import (
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/fold"
	"lidelle/internal/keymap"
	"lidelle/locales"
)

func TestLineEndCursorsPhysicalLinesAndUndo(t *testing.T) {
	onOS(t, "darwin")
	const original = "é😀\n\nfinal"
	hs, d := editHarness(t, "lineends.txt", original)
	hs.place(d, 1, 4) // ends at the start of final
	hs.tt.TypeKey(ui.Shift|ui.Alt, ui.KeyI, "ï")
	hs.settle()
	expectText(t, d, original)
	expectSpans(t, d, [2]int{2, 2}, [2]int{3, 3})
	expectSel(t, d, 3, 3)
	hs.tt.Type("!")
	hs.settle()
	expectText(t, d, "é😀!\n!\nfinal")
	hs.key(ui.Cmd, ui.KeyZ)
	expectText(t, d, original)
	expectSpans(t, d, [2]int{2, 2}, [2]int{3, 3})

	hs.place(d, 9, 1) // reverse selection includes the last unterminated line
	hs.a.run(cmdAddCursorsToLineEnds)
	hs.settle()
	expectSpans(t, d, [2]int{2, 2}, [2]int{3, 3}, [2]int{9, 9})
	expectSel(t, d, 2, 2)
}

func TestLineEndCursorsDeduplicateAndSkipFolds(t *testing.T) {
	hs, d := editHarness(t, "lineends.txt", "abcde\nf1\nf2\nf3\nend")
	hs.setSpans(d, [2]int{0, 2}, [2]int{3, 5}, [2]int{6, 18})
	d.addFold(d.buf.Snapshot(), fold.Range{Start: 0, End: 2})
	hs.a.run(cmdAddCursorsToLineEnds)
	hs.settle()
	expectSpans(t, d, [2]int{5, 5}, [2]int{14, 14}, [2]int{18, 18})
	expectSel(t, d, 18, 18)
}

func TestLineEndCursorsDoNotSplitWrappedLines(t *testing.T) {
	wrapped := strings.Repeat("測試 long line ", 180)
	hs, d := editHarness(t, "lineends.txt", wrapped+"\n")
	hs.a.run("view.wordWrap")
	hs.settle()
	if len(d.lines.Rows(0)) < 2 {
		t.Fatal("the fixture did not wrap")
	}
	snap := d.buf.Snapshot()
	_, end := snap.LineRange(0)
	hs.place(d, 0, snap.Len())
	hs.a.run(cmdAddCursorsToLineEnds)
	hs.settle()
	expectSpans(t, d, [2]int{end, end})

	hs.place(d, snap.Len(), snap.Len())
	hs.a.run(cmdAddCursorsToLineEnds)
	hs.settle()
	expectSpans(t, d, [2]int{snap.Len(), snap.Len()})
}

func TestLineEndCursorsLimitLeavesSelections(t *testing.T) {
	hs, d := editHarness(t, "lineends.txt", strings.Repeat("x\n", maxSpans)+"x")
	n := d.buf.Len()
	hs.place(d, 0, n)
	hs.a.run(cmdAddCursorsToLineEnds)
	hs.settle()
	expectSpans(t, d, [2]int{0, n})
	msg := locales.Wave2A(locales.LineEndCursorsLimit, maxSpans)
	if !hs.tt.HasText(msg) {
		t.Errorf("selection limit did not display %q", msg)
	}
}

func TestLineEndCursorsRespectInspectorAndRebinding(t *testing.T) {
	onOS(t, "linux")
	hs, d := editHarness(t, "lineends.txt", "one\ntwo")
	a := hs.a
	hs.place(d, 0, 7)
	if a.wave2aEditorKey(d, ui.InputEvent{Kind: ui.InputKeyDown, Key: ui.KeyI, Mods: ui.Shift | ui.Alt}) {
		t.Fatal("line-end cursors took the Inspector shortcut")
	}
	if keys, ok := keymap.ParseAccel(platformAccel("view.inspector", "Alt+CmdOrCtrl+I")); !ok ||
		keys.Mods != ui.Shift|ui.Alt || keys.Key != ui.KeyI {
		t.Fatal("the Inspector lost its Shift+Alt+I shortcut")
	}
	withKeys(t, a, `[{"key":"ctrl+shift+9","command":"sel.addCursorsToLineEnds","when":"editorTextFocus"}]`)
	hs.place(d, 0, 7)
	hs.key(ui.Ctrl|ui.Shift, ui.Key9)
	expectSpans(t, d, [2]int{3, 3}, [2]int{7, 7})
}
