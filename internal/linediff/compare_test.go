package linediff

import (
	"slices"
	"strconv"
	"testing"
)

func TestComparisonKeepsSparseEditsOnGo(t *testing.T) {
	a := make([]string, 100_000)
	for i := range a {
		a[i] = strconv.Itoa(i)
	}
	for _, shifted := range []bool{false, true} {
		b := slices.Clone(a)
		b[500], b[50_000], b[90_000] = "x", "y", "z"
		if shifted {
			b = slices.Insert(b, 1_000, "inserted")
			b = slices.Delete(b, 95_000, 95_001)
		}
		got := hunksWithin(a, b, maxEdits, func([]string, []string, int) ([]Hunk, bool) {
			t.Fatal("sparse edit reached the native loader")
			return nil, false
		})
		if want := Hunks(a, b); !slices.Equal(got, want) {
			t.Fatalf("hunks = %v, want %v", got, want)
		}
	}
}

func TestComparisonFallsBackAfterTrimming(t *testing.T) {
	a, b := make([]string, 4_100), make([]string, 4_100)
	for i := range a {
		a[i], b[i] = "before", "after"
	}
	a[0], b[0], a[len(a)-1], b[len(b)-1] = "start", "start", "end", "end"
	calls := 0
	got := hunksWithin(a, b, maxEdits, func(a, b []string, prefix int) ([]Hunk, bool) {
		calls++
		if prefix != 1 || len(a) != 4_098 || len(b) != 4_098 {
			t.Fatalf("native input has prefix %d and lengths %d, %d", prefix, len(a), len(b))
		}
		return nil, false
	})
	if want := Hunks(a, b); calls != 1 || !slices.Equal(got, want) {
		t.Fatalf("calls = %d, hunks = %v, want %v", calls, got, want)
	}
}
