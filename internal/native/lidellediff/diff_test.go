package lidellediff

import (
	"encoding/binary"
	"math/rand/v2"
	"slices"
	"strings"
	"testing"
)

func TestMyersPreservesByteLines(t *testing.T) {
	a := []string{"anchor\r", "one\n\xff\x00", "", "tail\r"}
	b := []string{"anchor\r", "changed\x00", "", "tail\r", ""}
	got, ok := Myers(a, b)
	if !ok && loadMyers() == nil {
		t.Skip("native diff library unavailable")
	}
	want := []Hunk{{1, 1, 1, 1}, {4, 0, 4, 1}}
	if !ok || !slices.Equal(got, want) {
		t.Fatalf("hunks = %v, %v, want %v", got, ok, want)
	}
}

func TestMyersReplaysRepeatedLines(t *testing.T) {
	if loadMyers() == nil {
		t.Skip("native diff library unavailable")
	}
	r := rand.New(rand.NewPCG(3, 11))
	lines := []string{"", "a\r", "a", "b", "c", "重复"}
	for range 500 {
		a := make([]string, r.IntN(80))
		b := make([]string, r.IntN(80))
		for _, side := range [][]string{a, b} {
			for i := range side {
				side[i] = lines[r.IntN(len(lines))]
			}
		}
		hs, ok := Myers(a, b)
		if !ok {
			t.Fatalf("rejected diff from %q to %q", a, b)
		}
		var rebuilt []string
		at := 0
		for _, h := range hs {
			rebuilt = append(rebuilt, a[at:h.A]...)
			rebuilt = append(rebuilt, b[h.B:h.B+h.BLen]...)
			at = h.A + h.ALen
		}
		rebuilt = append(rebuilt, a[at:]...)
		if !slices.Equal(rebuilt, b) {
			t.Fatalf("replayed %q, want %q", rebuilt, b)
		}
	}
}

func TestDecodeRejectsInvalidHunks(t *testing.T) {
	a, b := []string{"a", "same", "c"}, []string{"x", "same", "z"}
	for _, tc := range []struct {
		name   string
		fields []uint32
		count  int32
	}{
		{"error status", nil, -2},
		{"too many records", []uint32{0, 1, 0, 1}, 2},
		{"empty hunk", []uint32{0, 0, 0, 0}, 1},
		{"bad start", []uint32{0, 1, 4, 1}, 1},
		{"oversized count", []uint32{0, 1, 0, ^uint32(0)}, 1},
		{"overlap", []uint32{0, 1, 0, 1, 0, 3, 0, 3}, 2},
		{"changed gap", []uint32{2, 1, 2, 1}, 1},
		{"changed tail", []uint32{0, 1, 0, 1}, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var out []byte
			for _, x := range tc.fields {
				out = binary.LittleEndian.AppendUint32(out, x)
			}
			if hs, ok := decodeHunks(a, b, out, tc.count); ok {
				t.Fatalf("accepted invalid hunks %v", hs)
			}
		})
	}
}

func TestFlatSizeLimits(t *testing.T) {
	if flatSize(make([]string, maxLines+1)) >= 0 || flatSize([]string{strings.Repeat("x", maxTextBytes), "y"}) >= 0 {
		t.Fatal("accepted input exceeding native buffer limits")
	}
}
