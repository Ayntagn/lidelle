package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"testing"
	"time"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/kernel/media"
	"lidelle/locales"
)

func TestMediaTaskReleasesUndrainedResult(t *testing.T) {
	a := &app{}
	file, err := os.CreateTemp(t.TempDir(), "pending-")
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	applied := false
	cancel := mediaTask(a, t.Context(), func(context.Context) (*mediaFile, error) {
		return &mediaFile{reader: file, close: func() { _ = file.Close() }}, nil
	}, (*mediaFile).release, func(*mediaFile, error) {
		applied = true
	})
	defer cancel()

	ticker := time.NewTicker(time.Millisecond)
	defer ticker.Stop()
	timeout := time.After(settleTimeout)
	for {
		a.mu.Lock()
		queued := len(a.queue) != 0
		a.mu.Unlock()
		if queued {
			break
		}
		select {
		case <-ticker.C:
		case <-timeout:
			t.Fatal("media worker did not queue its result")
		}
	}
	cancel()
	if _, err := file.Stat(); !errors.Is(err, os.ErrClosed) {
		t.Fatalf("descriptor still open with result undrained: %v", err)
	}
	a.drain()
	if applied {
		t.Fatal("canceled result was applied after the queue resumed")
	}
}

func TestHexViewerFindCopyAndSuspend(t *testing.T) {
	hs := newHarness(t, true)
	a, tt := hs.a, hs.tt
	tt.SetSize(640, 444)
	path := hs.path("paged.bin")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	size := int64(media.HexCopyLimit + 1)
	if err := f.Truncate(size); err != nil {
		t.Fatal(err)
	}
	const offset = media.HexPageSize - 2
	if _, err := f.WriteAt([]byte("ACROSS"), offset); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}

	a.openFile(path, true)
	hs.until("Hex Viewer", func() bool {
		v := a.activeViewer()
		return v != nil && v.hex != nil && v.hex.pages != nil
	})
	v := a.activeViewer()
	h := v.hex
	if h.file.size != size || !tt.HasText("0x00000000") || !tt.HasText("Hex Bytes") {
		t.Fatalf("missing first page: size %d, texts %q", h.file.size, tt.Texts())
	}
	if err := tt.Click(locales.HexGoToOffset()); err != nil {
		t.Fatal(err)
	}
	tt.Type("0x10010")
	tt.Key(0, ui.KeyEnter)
	hs.until("the jumped offset", func() bool { return h.caret == 0x10010 })
	a.run("edit.find")
	hs.settle()
	tt.Type("ACROSS")
	tt.Key(0, ui.KeyEnter)
	hs.until("ASCII match across the page", func() bool { return h.match == offset })
	lo, hi := h.selection()
	if lo != offset || hi != offset+6 || h.caret != offset {
		t.Fatalf("match selection = %d:%d, current %d", lo, hi, h.caret)
	}

	if err := tt.Click(locales.HexASCII()); err != nil {
		t.Fatal(err)
	}
	hs.until("hex search mode", func() bool { return h.asHex })
	a.run("edit.find")
	hs.settle()
	tt.Type("41 43 52 4F 53 53")
	tt.Key(0, ui.KeyEnter)
	hs.until("hex match across the page", func() bool { return h.lastQuery == "41 43 52 4F 53 53" })
	if err := tt.Click(locales.HexCopy()); err != nil {
		t.Fatal(err)
	}
	hs.until("the copied range", func() bool { return tt.Clipboard() == "41 43 52 4F 53 53" })
	a.hexInput(v, ui.InputEvent{Kind: ui.InputKeyDown, Key: ui.KeyA, Mods: ui.Cmd})
	if err := tt.Click(locales.HexCopy()); err != nil {
		t.Fatal(err)
	}
	hs.until("copy limit feedback", func() bool { return h.message == locales.HexCopyLimit() })
	if tt.Clipboard() != "41 43 52 4F 53 53" {
		t.Fatal("an oversized copy replaced the clipboard")
	}

	ctx := h.ctx
	tab := a.activeTab()
	a.openFile(hs.path("main.go"), true)
	hs.settle()
	if h.file != nil || h.pages != nil || ctx.Err() == nil {
		t.Fatal("hiding the tab kept its file, pages, or work alive")
	}
	col, i := a.locate(tab)
	a.activate(col, i, true)
	hs.until("the reopened Hex Viewer", func() bool { return h.pages != nil })
	if h.caret != size-1 {
		t.Fatalf("current offset after showing tab = %d, want %d", h.caret, size-1)
	}
	a.run("file.close")
	hs.settle()
	if h.file != nil || h.pages != nil {
		t.Fatal("closing the tab kept its file or pages alive")
	}
}

func TestOpenTextAsHexUsesDiskBytes(t *testing.T) {
	hs := newHarness(t, false)
	path := hs.path("utf8.txt")
	data := []byte{0xEF, 0xBB, 0xBF, 'h', 'i', '\r', '\n'}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	hs.a.openFile(path, true)
	hs.settle()
	if hs.a.activeEditor() == nil {
		t.Fatal("expected a text tab")
	}
	hs.a.run("go.commands")
	hs.settle()
	hs.tt.Type("十六进制")
	hs.settle()
	hs.tt.Key(0, ui.KeyEnter)
	hs.until("the raw bytes", func() bool {
		v := hs.a.activeViewer()
		return v != nil && v.hex != nil && v.hex.pages != nil
	})
	v := hs.a.activeViewer()
	row, err := v.hex.pages.Row(0)
	if !v.rawHex || err != nil || !bytes.Equal(row, data) {
		t.Fatalf("raw bytes = %x, %v, explicit Hex = %v", row, err, v.rawHex)
	}

	menuPath := hs.path("raw-by-menu.txt")
	if err := os.WriteFile(menuPath, data, 0o644); err != nil {
		t.Fatal(err)
	}
	hs.until("the new Explorer file", func() bool { return hs.tt.HasText("raw-by-menu.txt") })
	if err := hs.tt.RightClick("raw-by-menu.txt"); err != nil {
		t.Fatal(err)
	}
	if err := hs.tt.ChooseMenuItem(locales.CmdFileOpenAsHex()); err != nil {
		t.Fatal(err)
	}
	hs.until("Explorer Hex Viewer", func() bool {
		v := hs.a.activeViewer()
		return v != nil && v.path == menuPath && v.rawHex && v.hex.file != nil
	})
}
