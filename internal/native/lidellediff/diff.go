// Package lidellediff binds the optional native line diff.
package lidellediff

import (
	"encoding/binary"
	"runtime"
	"slices"
	"sync"
	"unsafe"
)

// Keep the buffer limits and record layout in sync with rust/src/lib.rs.
const (
	maxLines     = 200_000
	maxTextBytes = 16 << 20
	hunkBytes    = 4 * 4
)

// Hunk replaces ALen lines from A with BLen lines from B.
type Hunk struct{ A, ALen, B, BLen int }

type myersFunc func(
	a *byte, aLen uintptr, aOffsets *uint32, aOffsetsLen uintptr,
	b *byte, bLen uintptr, bOffsets *uint32, bOffsetsLen uintptr,
	out *byte, outLen uintptr,
) int32

// File comparisons run on background workers. Limit their combined native
// scratch space to one diff at a time.
var diffMu sync.Mutex

// Myers compares lines by byte content. It reports false when the native
// library is unavailable, the input exceeds its limits, or the result is invalid.
func Myers(a, b []string) ([]Hunk, bool) {
	aSize, bSize := flatSize(a), flatSize(b)
	if aSize < 0 || bSize < 0 {
		return nil, false
	}
	run := loadMyers()
	if run == nil {
		return nil, false
	}
	diffMu.Lock()
	defer diffMu.Unlock()
	return runMyers(run, a, b, aSize, bSize)
}

func flatSize(lines []string) int {
	if len(lines) > maxLines {
		return -1
	}
	size := 0
	for _, line := range lines {
		if len(line) > maxTextBytes-size {
			return -1
		}
		size += len(line)
	}
	return size
}

func flatten(lines []string, size int) ([]byte, []uint32) {
	text := make([]byte, 0, size)
	offsets := make([]uint32, len(lines)+1)
	for i, line := range lines {
		text = append(text, line...)
		offsets[i+1] = uint32(len(text))
	}
	return text, offsets
}

func runMyers(run myersFunc, a, b []string, aSize, bSize int) ([]Hunk, bool) {
	at, ao := flatten(a, aSize)
	bt, bo := flatten(b, bSize)
	// Each gap between hunks consumes an equal line on both sides.
	out := make([]byte, (min(len(a), len(b))+1)*hunkBytes)
	var pin runtime.Pinner
	defer pin.Unpin()
	if len(at) != 0 {
		pin.Pin(unsafe.SliceData(at))
	}
	if len(bt) != 0 {
		pin.Pin(unsafe.SliceData(bt))
	}
	pin.Pin(&ao[0])
	pin.Pin(&bo[0])
	pin.Pin(&out[0])
	n := run(unsafe.SliceData(at), uintptr(len(at)), &ao[0], uintptr(len(ao)),
		unsafe.SliceData(bt), uintptr(len(bt)), &bo[0], uintptr(len(bo)), &out[0], uintptr(len(out)))
	return decodeHunks(a, b, out, n)
}

// decodeHunks checks the ranges and the equality of the gaps between them
// so applying the hunks always reproduces b.
func decodeHunks(a, b []string, out []byte, n int32) ([]Hunk, bool) {
	if n < 0 || int(n) > len(out)/hunkBytes {
		return nil, false
	}
	var hs []Hunk
	if n != 0 {
		hs = make([]Hunk, n)
	}
	ai, bi := 0, 0
	for i := range hs {
		r := out[i*hunkBytes:][:hunkBytes]
		h := Hunk{
			A:    int(binary.LittleEndian.Uint32(r[0:4])),
			ALen: int(binary.LittleEndian.Uint32(r[4:8])),
			B:    int(binary.LittleEndian.Uint32(r[8:12])),
			BLen: int(binary.LittleEndian.Uint32(r[12:16])),
		}
		if h.A < ai || h.A > len(a) || uint(h.ALen) > uint(len(a)-h.A) ||
			h.B < bi || h.B > len(b) || uint(h.BLen) > uint(len(b)-h.B) ||
			h.ALen == 0 && h.BLen == 0 || i != 0 && h.A == ai ||
			!slices.Equal(a[ai:h.A], b[bi:h.B]) {
			return nil, false
		}
		hs[i] = h
		ai, bi = h.A+h.ALen, h.B+h.BLen
	}
	if !slices.Equal(a[ai:], b[bi:]) {
		return nil, false
	}
	return hs, true
}
