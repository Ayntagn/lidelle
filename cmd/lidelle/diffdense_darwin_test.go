//go:build darwin && !ios && (arm64 || amd64)

package main

import (
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"

	"lidelle/internal/linediff"
	"lidelle/internal/native/lidellediff"
)

func TestDiffDenseLocalComparison(t *testing.T) {
	if _, ok := lidellediff.Myers(nil, nil); !ok {
		t.Skip("native diff library unavailable")
	}
	hs := newHarness(t, false)
	const lines = 12_500
	old, new := make([]string, lines), make([]string, lines)
	for i := range old {
		old[i] = "line " + strconv.Itoa(i)
		new[i] = old[i]
		switch i % 5 {
		case 1:
			new[i] += " \t"
		case 2:
			new[i] = "edit " + old[i]
		case 4:
			old[i], new[i] = "repeat", "repeat"
		}
	}
	left, right := hs.path("left.txt"), hs.path("right.txt")
	if err := os.WriteFile(left, []byte(strings.Join(old, "\r\n")+"\r\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(right, []byte(strings.Join(new, "\n")), 0o644); err != nil {
		t.Fatal(err)
	}
	a := hs.a
	a.settings.DiffWhitespace = "eol"
	v := newLocalCompareView(layoutSplit, left, right)
	f := v.files[0]
	if !a.refreshDiffFile(v, f) {
		t.Fatal("comparison did not start")
	}
	hs.settleDiff(v)
	if f.binary || f.err != "" || len(f.hunks) != lines/5 || len(f.pairs) != lines || len(f.unified) != lines+lines/5 {
		t.Fatalf("binary=%v, error=%q, hunks=%d, pairs=%d, unified=%d", f.binary, f.err, len(f.hunks), len(f.pairs), len(f.unified))
	}
	for i, h := range f.hunks {
		at := 5*i + 2
		if h != (linediff.Hunk{A: at, ALen: 1, B: at, BLen: 1}) || f.pairs[at].hunk != i {
			t.Fatalf("hunk %d has range %v and row %v", i, h, f.pairs[at])
		}
	}
	if !slices.Equal(f.old.lines, old) || !slices.Equal(f.new.lines, new) {
		t.Fatal("the comparison changed the original lines")
	}

	// A dense input with a NUL in the header is still shown as binary.
	if err := os.WriteFile(right, []byte("\x00"+strings.Join(new, "\n")), 0o644); err != nil {
		t.Fatal(err)
	}
	v = newLocalCompareView(layoutSplit, left, right)
	f = v.files[0]
	if !a.refreshDiffFile(v, f) {
		t.Fatal("binary comparison did not start")
	}
	hs.settleDiff(v)
	if !f.binary || len(f.hunks) != 0 {
		t.Fatalf("binary=%v, hunks=%d", f.binary, len(f.hunks))
	}
}

func BenchmarkDiffComparison(b *testing.B) {
	for _, fixture := range []string{"Sparse", "Substitutions", "Disjoint"} {
		b.Run(fixture, func(b *testing.B) {
			old, new := diffComparisonLines(fixture)
			for _, backend := range []struct {
				name string
				diff func([]string, []string) []linediff.Hunk
			}{
				{"Go", linediff.Hunks},
				{"Compare", linediff.CompareHunks},
			} {
				b.Run(backend.name, func(b *testing.B) {
					want := 1
					if fixture == "Sparse" {
						want = 3
					} else if fixture == "Substitutions" && backend.name == "Compare" {
						want = 10_000
					}
					hs := backend.diff(old, new)
					if len(hs) != want || !slices.Equal(linediff.Apply(old, new, hs), new) {
						b.Fatalf("got %d hunks, want %d that replay", len(hs), want)
					}
					b.Run("Hunks", func(b *testing.B) {
						b.ReportAllocs()
						for b.Loop() {
							backend.diff(old, new)
						}
					})
					b.Run("Rows", func(b *testing.B) {
						b.ReportAllocs()
						for b.Loop() {
							hs := linediff.Split(old, new, backend.diff(old, new))
							lineRows(old, new, hs)
						}
					})
				})
			}
		})
	}
}

func diffComparisonLines(fixture string) (old, new []string) {
	n := 50_000
	if fixture == "Sparse" {
		n = 100_000
	}
	old, new = make([]string, n), make([]string, n)
	for i := range old {
		old[i] = "line " + strconv.Itoa(i)
		new[i] = old[i]
		if fixture == "Disjoint" || fixture == "Substitutions" && i%5 == 0 {
			new[i] = "change " + strconv.Itoa(i)
		}
	}
	if fixture == "Sparse" {
		new[500], new[50_000], new[90_000] = "one", "two", "three"
	}
	return old, new
}
