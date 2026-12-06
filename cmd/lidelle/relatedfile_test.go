package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/pagedtext"
	"lidelle/internal/remote"
	"lidelle/internal/vfs"
	"lidelle/locales"
)

func TestRelatedFileCandidates(t *testing.T) {
	dir := filepath.Join("project", "with spaces")
	for _, tc := range []struct {
		from string
		want []string
	}{
		{"a.b.go", []string{"a.b_test.go"}},
		{"a.b_test.go", []string{"a.b.go"}},
		{"unit.h", []string{"unit.c", "unit.cpp", "unit.m"}},
		{"unit.c", []string{"unit.h"}},
		{"unit.cpp", []string{"unit.h"}},
		{"unit.m", []string{"unit.h"}},
		{"a.b.ts", []string{"a.b.test.ts", "a.b.spec.ts"}},
		{"a.b.test.ts", []string{"a.b.ts"}},
		{"a.b.spec.ts", []string{"a.b.ts"}},
		{"text.txt", nil},
	} {
		var want []string
		for _, name := range tc.want {
			want = append(want, filepath.Join(dir, name))
		}
		if got := relatedFileCandidates(filepath.Join(dir, tc.from)); !slices.Equal(got, want) {
			t.Errorf("%s candidates = %q, want %q", tc.from, got, want)
		}
	}
	for from, want := range map[string]string{
		"/ssh:box/srv/with spaces/file.test.ts": "/ssh:box/srv/with spaces/file.ts",
		"/wsl:Ubuntu/home/me/main_test.go":      "/wsl:Ubuntu/home/me/main.go",
	} {
		if got := relatedFileCandidates(from); !slices.Equal(got, []string{want}) {
			t.Errorf("%s candidates = %q, want %q", from, got, want)
		}
	}
}

func TestRelatedFileKeyboardAndHistory(t *testing.T) {
	onOS(t, "darwin")
	hs, _ := editHarness(t, "a.b.go", "package demo\n")
	a := hs.a
	writeRelatedFile(t, hs.path("a.b_test.go"), "package demo\n")
	a.run("view.splitRight")
	hs.settle()
	d, col := a.activeEditor(), a.column()
	hs.place(d, 4, 4)
	hs.key(ui.Super|ui.Alt|ui.Shift, ui.KeyO)
	if got := a.activeEditor(); got.path != hs.path("a.b_test.go") || a.column() != col {
		t.Fatalf("related file opened %q in column %d, want a.b_test.go in %d", got.path, a.column().id, col.id)
	}
	a.navGo(-1)
	hs.settle()
	if a.activeEditor() != d || a.column() != col {
		t.Fatal("navigation history did not return to the original editor")
	}
	expectSel(t, d, 4, 4)

	withKeys(t, a, `[
    {"key":"cmd+alt+shift+o","command":"-go.relatedFile"},
    {"key":"ctrl+shift+7","command":"go.relatedFile","when":"editorTextFocus"}
]`)
	hs.key(ui.Super|ui.Alt|ui.Shift, ui.KeyO)
	if a.activeEditor() != d {
		t.Fatal("the removed binding still jumped")
	}
	hs.key(ui.Ctrl|ui.Shift, ui.Key7)
	if got := a.activeEditor().path; got != hs.path("a.b_test.go") {
		t.Fatalf("rebound related file opened %q", got)
	}
}

func TestRelatedFileRestoresPagedBytePosition(t *testing.T) {
	onOS(t, "darwin")
	line := "// résumé\r\n"
	text := "package demo\r\n" + strings.Repeat(line, pagedtext.Threshold/len(line)+1)
	hs, d := editHarness(t, "large.go", text)
	if d.paged == nil {
		t.Fatal("the fixture did not open as a paged document")
	}
	writeRelatedFile(t, hs.path("large_test.go"), "package demo\n")
	at := int64(len(text) - len(line) + 3)
	if err := d.placePagedSelection([2]int64{at, at}); err != nil {
		t.Fatal(err)
	}
	hs.settle()
	hs.key(ui.Super|ui.Alt|ui.Shift, ui.KeyO)
	a := hs.a
	if got := a.activeEditor().path; got != hs.path("large_test.go") {
		t.Fatalf("paged editor shortcut opened %q", got)
	}
	a.navGo(-1)
	hs.settle()
	if a.activeEditor() != d || d.pageView.sel != [2]int64{at, at} {
		t.Fatalf("Go Back did not restore paged byte offset %d", at)
	}
}

func TestRelatedFilePickerAndNoRegularFiles(t *testing.T) {
	hs, d := editHarness(t, "unit.h", "/* header */\n")
	a := hs.a
	c, cpp, m := hs.path("unit.c"), hs.path("unit.cpp"), hs.path("unit.m")
	writeRelatedFile(t, c, "/* C */\n")
	writeRelatedFile(t, cpp, "/* C++ */\n")
	if err := os.Mkdir(m, 0o755); err != nil {
		t.Fatal(err)
	}
	a.run(cmdRelatedFile)
	hs.until("the related file selector", func() bool { return a.pluginPick.open })
	items := a.pluginPick.items
	if len(items) != 2 || items[0].Label != "unit.c" || items[1].Label != "unit.cpp" {
		t.Fatalf("offered %+v", items)
	}
	hs.key(0, ui.KeyEscape)
	if a.pluginPick.open || a.relatedFileProbe() != nil || a.activeEditor() != d {
		t.Fatal("Escape did not release the picker or changed the editor")
	}

	a.run(cmdRelatedFile)
	hs.until("the related file selector", func() bool { return a.pluginPick.open })
	a.closePluginPicker(1)
	hs.settle()
	if got := a.activeEditor().path; got != cpp {
		t.Fatalf("picked %q, want %q", got, cpp)
	}
	a.run(cmdRelatedFile)
	hs.settle()
	if a.activeEditor() != d {
		t.Fatal("reverse navigation from C++ did not open the header")
	}
	for _, file := range []string{c, cpp} {
		if err := os.Remove(file); err != nil {
			t.Fatal(err)
		}
	}
	a.run(cmdRelatedFile)
	hs.settle()
	if a.activeEditor() != d || !hs.tt.HasText(locales.Wave2A(locales.RelatedFileNone)) {
		t.Fatal("a directory candidate was accepted or no empty-result notice showed")
	}
}

func TestRelatedFileSupersedesBlockedProbe(t *testing.T) {
	hs, d := editHarness(t, "first.go", "package demo\n")
	a := hs.a
	writeRelatedFile(t, hs.path("first_test.go"), "package demo\n")
	writeRelatedFile(t, hs.path("second.go"), "package demo\n")
	writeRelatedFile(t, hs.path("second_test.go"), "package demo\n")
	a.openFile(hs.path("second.go"), true)
	hs.settle()
	second := a.activeEditor()
	a.openFile(d.path, true)
	hs.settle()

	started, release := make(chan struct{}), make(chan struct{})
	probe := func(paths []string) (map[string]fs.FileInfo, error) {
		close(started)
		<-release
		return vfs.StatMany(paths)
	}
	a.probeRelatedFile(d, probe)
	<-started
	defer func() {
		if release != nil {
			close(release)
		}
	}()
	a.probeRelatedFile(d, probe) // an identical request joins the active one
	a.openFile(second.path, true)
	secondStarted := make(chan struct{})
	a.probeRelatedFile(second, func(paths []string) (map[string]fs.FileInfo, error) {
		close(secondStarted)
		return vfs.StatMany(paths)
	})
	if p := a.relatedFileProbe(); p == nil || p.editor != second {
		t.Fatalf("the latest request was not queued, active editor matches = %v, notices = %v", a.activeEditor() == second, a.notes)
	}
	select {
	case <-secondStarted:
		t.Fatal("a second StatMany started while the first was still blocked")
	default:
	}
	close(release)
	release = nil
	hs.settle()
	if got := a.activeEditor().path; got != hs.path("second_test.go") {
		t.Fatalf("jumped to %q instead of the latest request", got)
	}
}

func TestRelatedFileIgnoresReplyAfterProjectSwitch(t *testing.T) {
	hs, d := editHarness(t, "a.go", "package demo\n")
	a := hs.a
	writeRelatedFile(t, hs.path("a_test.go"), "package demo\n")
	next := t.TempDir()
	release := make(chan struct{})
	a.probeRelatedFile(d, func(paths []string) (map[string]fs.FileInfo, error) {
		<-release
		return vfs.StatMany(paths)
	})
	a.openFolder(next)
	close(release)
	hs.settle()
	if a.root != next || len(a.nav.places) != 0 || a.pluginPick.open || a.relatedFileProbe() != nil {
		t.Fatal("a stale reply changed the new project's navigation or selector")
	}
	if got := a.activeEditor(); got != nil && got.path == hs.path("a_test.go") {
		t.Fatal("a stale reply opened the previous project's file")
	}
}

func TestRelatedFileConnectedAndOffline(t *testing.T) {
	t.Run("connected", func(t *testing.T) {
		hs, conn, dir := remoteHarness(t)
		a := hs.a
		if _, err := conn.Run(nil, `printf 'package main\n' > "$1"`, dir+"/main_test.go"); err != nil {
			t.Fatal(err)
		}
		source := conn.Path(dir + "/main.go")
		a.openFile(source, true)
		hs.until("the remote source file", func() bool {
			return a.activeEditor() != nil && a.activeEditor().path == source && !a.activeEditor().unread()
		})
		a.run(cmdRelatedFile)
		want := conn.Path(dir + "/main_test.go")
		hs.until("the related remote file", func() bool {
			return a.activeEditor() != nil && a.activeEditor().path == want && !a.activeEditor().unread()
		})
	})
	t.Run("offline", func(t *testing.T) {
		remoteOnly(t)
		hs := newHarness(t, false)
		a := hs.a
		a.openFile(remote.Path("related-offline.invalid", "/srv/main.go"), true)
		hs.settle()
		a.probeRelatedFile(a.activeEditor(), func(paths []string) (map[string]fs.FileInfo, error) {
			t.Error("an offline related-file request ran StatMany")
			return nil, nil
		})
		hs.settle()
		if !hs.tt.HasText(locales.Wave2A(locales.RelatedFileOffline)) {
			t.Fatal("the offline request did not explain the connection requirement")
		}
	})
}

func TestRelatedFileDisconnectBeforeSelection(t *testing.T) {
	useFakeSSH(t)
	hs := newHarness(t, false)
	a := hs.a
	conn := remote.For("related-picker.invalid")
	conn.Acquire()
	t.Cleanup(conn.Release)
	conn.Connect()
	hs.until("the fake SSH connection", conn.Connected)
	writeRelatedFile(t, hs.path("unit.h"), "/* Header */\n")
	writeRelatedFile(t, hs.path("unit.c"), "/* C */\n")
	writeRelatedFile(t, hs.path("unit.cpp"), "/* C++ */\n")
	a.openFile(conn.Path(hs.path("unit.h")), true)
	hs.until("the remote header", func() bool {
		return a.activeEditor() != nil && !a.activeEditor().unread()
	})
	d := a.activeEditor()

	a.run(cmdRelatedFile)
	hs.until("the remote related files", func() bool { return a.pluginPick.open })
	conn.Disconnect()
	a.closePluginPicker(0)
	hs.settle()
	if a.activeEditor() != d || len(a.nav.places) != 0 || a.relatedFileProbe() != nil {
		t.Fatal("a disconnected selection changed the active file or navigation history")
	}
	if !hs.tt.HasText(locales.Wave2A(locales.RelatedFileOffline)) {
		t.Fatal("the disconnected selection did not show the connection requirement")
	}
}

func writeRelatedFile(t *testing.T, path, text string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(text), 0o644); err != nil {
		t.Fatal(err)
	}
}
