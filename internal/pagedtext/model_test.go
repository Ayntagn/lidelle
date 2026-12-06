package pagedtext

import (
	"bytes"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"lidelle/internal/kernel/text"
)

func TestPagedEditFrozenOriginalAndConflict(t *testing.T) {
	ctx := context.Background()
	file := filepath.Join(t.TempDir(), "large.log")
	before := "\ufeff" + strings.Repeat("first 😺\r\n", 60_000) + "last\r\n"
	if err := os.WriteFile(file, []byte(before), 0o640); err != nil {
		t.Fatal(err)
	}
	p, info, err := Open(ctx, file)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(p.Close)
	if info.Size() != int64(len(before)) || p.TextStart() != 3 {
		t.Fatal("lost file size or BOM")
	}
	last, err := p.LineOffset(ctx, 60_000)
	if err != nil {
		t.Fatal(err)
	}
	window, err := p.ReadWindow(ctx, last, 32<<10)
	if err != nil || window.Text != "last\n" {
		t.Fatalf("last viewport = %q, %v", window.Text, err)
	}
	if changed, err := p.Replace(window, 0, 4, "new 😸"); !changed || err != nil || !p.Modified() {
		t.Fatalf("replace = %v, %v, dirty = %v", changed, err, p.Modified())
	}
	if !p.Undo(false) || p.Modified() || !p.Undo(true) || !p.Modified() {
		t.Fatal("undo and redo did not restore revisions")
	}
	if _, err := p.Save(ctx, file, false); err != nil {
		t.Fatal(err)
	}
	after := strings.TrimSuffix(before, "last\r\n") + "new 😸\r\n"
	if data, err := os.ReadFile(file); err != nil || string(data) != after || p.Modified() {
		t.Fatalf("saved content or revision differs, err = %v", err)
	}
	if info, err := os.Stat(file); err != nil || info.Mode().Perm() != 0o640 {
		t.Fatalf("save lost permissions: %v, %v", info, err)
	}
	if err := os.WriteFile(file, []byte("outside"), 0o640); err != nil {
		t.Fatal(err)
	}
	r, _, err := p.OpenReader(ctx)
	if err != nil {
		t.Fatal(err)
	}
	data, err := io.ReadAll(r)
	r.Close()
	if err != nil || !bytes.Equal(data, []byte(after[3:])) {
		t.Fatalf("open revision changed with outside write: %v", err)
	}
	if _, err := p.Save(ctx, file, false); !errors.Is(err, ErrDiskConflict) {
		t.Fatalf("overwrote external change: %v", err)
	}
}

func TestPagedCapturedReaderSurvivesClose(t *testing.T) {
	ctx := context.Background()
	file := filepath.Join(t.TempDir(), "large.txt")
	data := strings.Repeat("a line\n", 120_000)
	if err := os.WriteFile(file, []byte(data), 0o600); err != nil {
		t.Fatal(err)
	}
	p, _, err := Open(ctx, file)
	if err != nil {
		t.Fatal(err)
	}
	r, version, err := p.OpenReader(ctx)
	if err != nil || version != p.Version() {
		t.Fatalf("revision capture = %d, %v", version, err)
	}
	p.Close()
	t.Cleanup(func() { r.Close() })
	got, err := io.ReadAll(r)
	if err != nil || string(got) != data {
		t.Fatalf("reader after close = %d bytes, %v", len(got), err)
	}
}

func TestPagedSaveKeepsUnchangedSuffixAcrossRevisions(t *testing.T) {
	ctx := t.Context()
	path := filepath.Join(t.TempDir(), "crlf.log")
	original := []byte("\ufeff" + strings.Repeat("first 😺\r\n", 60_000))
	if err := os.WriteFile(path, original, 0o640); err != nil {
		t.Fatal(err)
	}
	p, _, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(p.Close)

	for _, line := range []int64{0, 11_000, 3} {
		at, err := p.LineOffset(ctx, line)
		if err != nil {
			t.Fatal(err)
		}
		page, err := p.ReadWindow(ctx, at, 32<<10)
		if err != nil {
			t.Fatal(err)
		}
		if changed, err := p.Replace(page, 0, 1, "F"); !changed || err != nil {
			t.Fatalf("edit on line %d = %v, %v", line, changed, err)
		}
		original[at] = 'F'
		info, err := p.Save(ctx, path, false)
		if err != nil {
			t.Fatal(err)
		}
		got, err := os.ReadFile(path)
		if err != nil || !bytes.Equal(got, original) || p.Modified() || info.Mode().Perm() != 0o640 {
			t.Fatalf("save on line %d changed other bytes or metadata: %v", line, err)
		}
	}
}

func benchmarkLog(b *testing.B, size int) string {
	b.Helper()
	file := filepath.Join(b.TempDir(), "fixture.log")
	line := "2026-12-05T10:30:04.000Z INFO editor test request completed successful operation.\n"
	const tail = "tail\n"
	body := strings.Repeat(line, (size-len(tail))/len(line))
	data := body + strings.Repeat("x", size-len(body)-len(tail)) + tail
	if err := os.WriteFile(file, []byte(data), 0o600); err != nil {
		b.Fatal(err)
	}
	return file
}

func TestReplaceWindowKeepsUpdatedBytesAndVersion(t *testing.T) {
	ctx := t.Context()
	path := filepath.Join(t.TempDir(), "events.log")
	if err := os.WriteFile(path, []byte("héllo\nnext line\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	model, _, err := Open(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer model.Close()
	page, err := model.ReadWindow(ctx, 0, 7)
	if err != nil {
		t.Fatal(err)
	}
	updated := "h世界llo\n"
	edited, changed, err := model.ReplaceWindow(page, 1, 3, updated)
	if err != nil || !changed || edited.Text != updated || edited.End != int64(len(updated)) {
		t.Fatalf("edit returned %+v, changed %v, error %v", edited, changed, err)
	}
	if _, changed, err := model.ReplaceWindow(edited, 1, 7, page.Text); err != nil || !changed {
		t.Fatalf("updated window could not be edited again: changed %v, error %v", changed, err)
	}
	all, err := model.ReadWindow(ctx, 0, 32)
	if err != nil || all.Text != "héllo\nnext line\n" {
		t.Fatalf("window edits produced %q, error %v", all.Text, err)
	}
}

func TestReplaceWindowGrowsAndKeepsMixedOffsets(t *testing.T) {
	ctx := t.Context()
	input := "first\r\nsecond\rthird\n" + strings.Repeat("keep reading\n", maxWindow)
	model, err := NewPaged(strings.NewReader(input), int64(len(input)))
	if err != nil {
		t.Fatal(err)
	}
	defer model.Close()
	page, err := model.ReadWindow(ctx, 0, maxWindow)
	if err != nil || page.End != maxWindow || page.EOF {
		t.Fatalf("initial window ends at %d, EOF %v, error %v", page.End, page.EOF, err)
	}
	updated := "first\n世界econd\n" + page.Text[len("first\nsecond\n"):]
	next, changed, err := model.ReplaceWindow(page, 6, 7, updated)
	if err != nil || !changed || next.Text != updated || next.End != maxWindow+5 || next.EOF {
		t.Fatalf("updated window length %d, end %d, EOF %v, changed %v, error %v", len(next.Text), next.End, next.EOF, changed, err)
	}
	if off, err := next.PhysicalOffset(len("first\n世界econd\n")); err != nil || off != int64(len("first\r\n世界econd\r")) {
		t.Fatalf("updated offset %d, error %v", off, err)
	}
	if next.endingAt(len("first\n世界econd\n")) != text.CR || page.endingAt(len("first\nsecond\n")) != text.CR {
		t.Fatal("the edit did not preserve line endings in both revisions")
	}
	restored, changed, err := model.ReplaceWindow(next, 6, 12, page.Text)
	if err != nil || !changed || restored.Text != page.Text || restored.End != page.End {
		t.Fatalf("restored window length %d, end %d, changed %v, error %v", len(restored.Text), restored.End, changed, err)
	}
}

func BenchmarkPagedOpen(b *testing.B) {
	ctx := context.Background()
	for _, mb := range []int{8, 32} {
		b.Run(strconv.Itoa(mb)+"MiB", func(b *testing.B) {
			file := benchmarkLog(b, mb<<20)
			b.ReportAllocs()
			for b.Loop() {
				p, info, err := Open(ctx, file)
				if err != nil {
					b.Fatal(err)
				}
				window, err := p.ReadWindow(ctx, 0, 32<<10)
				if info.Size() != int64(mb<<20) || err != nil || !strings.HasPrefix(window.Text, "2026-12-05") || len(window.Text) != 32<<10 {
					b.Fatalf("incorrect opening viewport: %d bytes, %v", len(window.Text), err)
				}
				b.StopTimer()
				p.Close()
				<-p.IndexDone()
				b.StartTimer()
			}
		})
	}
}

func BenchmarkPagedTailSave(b *testing.B) {
	ctx := context.Background()
	for _, mb := range []int{8, 32} {
		b.Run(strconv.Itoa(mb)+"MiB", func(b *testing.B) {
			file := benchmarkLog(b, mb<<20)
			p, _, err := Open(ctx, file)
			if err != nil {
				b.Fatal(err)
			}
			defer p.Close()
			<-p.IndexDone()
			b.ReportAllocs()
			want := "edit"
			for b.Loop() {
				b.StopTimer()
				window, err := p.ReadWindow(ctx, p.Size()-5, 32<<10)
				if err != nil {
					b.Fatal(err)
				}
				if changed, err := p.Replace(window, 0, 4, want); err != nil || !changed {
					b.Fatalf("edit did not apply: %v, %v", changed, err)
				}
				b.StartTimer()
				info, err := p.Save(ctx, file, false)
				if err != nil || info.Size() != int64(mb<<20) {
					b.Fatalf("wrong save size or error: %v, %v", info, err)
				}
				b.StopTimer()
				f, err := os.Open(file)
				if err != nil {
					b.Fatal(err)
				}
				var tail [5]byte
				_, err = f.ReadAt(tail[:], info.Size()-5)
				f.Close()
				if err != nil || string(tail[:]) != want+"\n" {
					b.Fatalf("wrong saved suffix: %q, %v", tail, err)
				}
				if want == "edit" {
					want = "tail"
				} else {
					want = "edit"
				}
				b.StartTimer()
			}
		})
	}
}
