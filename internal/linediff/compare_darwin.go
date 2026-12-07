//go:build darwin && !ios && (arm64 || amd64)

package linediff

import "lidelle/internal/native/lidellediff"

// CompareHunks returns line hunks for a file comparison, using the native
// backend for dense changes when it is available.
func CompareHunks(a, b []string) []Hunk {
	return hunksWithin(a, b, maxEdits, nativeHunks)
}

func nativeHunks(a, b []string, prefix int) ([]Hunk, bool) {
	rows, ok := lidellediff.Myers(a, b)
	if !ok {
		return nil, false
	}
	hunks := make([]Hunk, len(rows))
	for i, h := range rows {
		hunks[i] = Hunk{prefix + h.A, h.ALen, prefix + h.B, h.BLen}
	}
	return hunks, true
}
