package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"lidelle/internal/search"
)

func TestPagedFindRevealsNormalizedSearchOffsets(t *testing.T) {
	hs := newHarness(t, true)
	a := hs.a
	a.settings.AutoSave = false
	path := hs.path("paged-find.log")
	prefix := "\xef\xbb\xbf" + strings.Repeat("é header\r\n", 66_000) + "α "
	if err := os.WriteFile(path, []byte(prefix+"Last NeEdLe!\r\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	a.openFile(path, true)
	hs.settle()
	ed := a.activeEditor()
	a.openFind(true)
	a.find.query = "needle"
	hs.settle()
	from := int64(len(prefix) + len("Last "))
	want := [2]int64{from, from + int64(len("needle"))}
	if len(a.find.matches) != 1 || ed.pageView.sel != want {
		t.Fatalf("find spans %v, selected %v, want %v", a.find.matches, ed.pageView.sel, want)
	}
	a.find.with = "changed"
	a.replaceOne(ed, 1)
	hs.settle()
	b, _, err := ed.paged.Materialize(t.Context(), 1<<20)
	if err != nil || string(b) != prefix+"Last changed!\r\n" || !ed.undo() {
		t.Fatalf("paged replacement did not preserve other bytes and undo: %v", err)
	}
}

func TestWorkspaceLongMatchRetainsOnlyExcerpt(t *testing.T) {
	dir := t.TempDir()
	const name = "long-match.txt"
	match := strings.Repeat("é", 8000)
	if err := os.WriteFile(filepath.Join(dir, name), []byte("before "+match+" after\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	literal, _ := search.CompileLiteral(match, true, false)
	f := streamSearchFile(t.Context(), dir, name, newSearchSources(), literal, maxSearchMatches, false)
	if f == nil || len(f.matches) != 1 {
		t.Fatal("long literal not found")
	}
	hit := f.matches[0]
	if len(hit.hit) > previewBytes || hit.text != "" || hit.longRunes != 8000 ||
		!hit.sameText([]byte(match)) || hit.sameText([]byte(match[:len(match)-2]+"ê")) {
		t.Fatal("long match retained its source or lost its replacement identity")
	}
}

func BenchmarkWorkspaceStreamFold(b *testing.B) {
	for _, mib := range []int{16, 32} {
		b.Run(fmt.Sprintf("%dMiB", mib), func(b *testing.B) {
			dir := b.TempDir()
			const name = "workspace.log"
			const tail = "AUDIT_TAIL_NEEDLE\n"
			size := mib << 20
			record := "info request complete path=/example status=200\n"
			body := []byte(strings.Repeat(record, (size-len(tail))/len(record)+1))
			body = append(body[:size-len(tail)], tail...)
			if err := os.WriteFile(filepath.Join(dir, name), body, 0o600); err != nil {
				b.Fatal(err)
			}
			literal, _ := search.CompileLiteral("audit_tail_needle", false, false)
			sources := newSearchSources()
			b.SetBytes(int64(size))
			b.ReportAllocs()
			for b.Loop() {
				f := streamSearchFile(b.Context(), dir, name, sources, literal, maxSearchMatches, false)
				if f == nil || len(f.matches) != 1 || f.matches[0].start != size-len(tail) || f.matches[0].text != "AUDIT_TAIL_NEEDLE" {
					b.Fatal("search did not find the exact tail match")
				}
			}
		})
	}
}
