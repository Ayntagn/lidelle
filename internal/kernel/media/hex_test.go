package media

import (
	"bytes"
	"context"
	"errors"
	"io"
	"testing"
)

type countHexReads struct {
	io.ReaderAt
	reads map[int64]int
}

func (r *countHexReads) ReadAt(p []byte, at int64) (int, error) {
	r.reads[at/HexPageSize]++
	return r.ReaderAt.ReadAt(p, at)
}

func TestHexPagesLRU(t *testing.T) {
	data := make([]byte, 9*HexPageSize+3)
	for i := range 10 {
		data[i*HexPageSize] = byte(i)
	}
	reader := &countHexReads{ReaderAt: bytes.NewReader(data), reads: make(map[int64]int)}
	pages := NewHexPages(reader, int64(len(data)))
	rowAt := func(page int) []byte {
		t.Helper()
		row, err := pages.Row(int64(page * HexPageSize / HexBytesPerRow))
		if err != nil || row[0] != byte(page) {
			t.Fatalf("page %d read %v with %v", page, row, err)
		}
		return row
	}
	for i := range HexCachePages {
		rowAt(i)
	}
	rowAt(0)
	rowAt(8)
	rowAt(0)
	if reader.reads[0] != 1 || pages.recent.Len() != HexCachePages {
		t.Fatalf("recent page was evicted or the cache grew: %v", reader.reads)
	}
	rowAt(1)
	if reader.reads[1] != 2 {
		t.Fatalf("oldest page survived: %v", reader.reads)
	}
	if got := rowAt(9); len(got) != 3 {
		t.Fatalf("last row length = %d, want 3", len(got))
	}
}

func TestHexFindAcrossPage(t *testing.T) {
	data := make([]byte, 2*HexPageSize+19)
	offset := int64(HexPageSize - 2)
	pattern := []byte{0x44, 0x45, 0x41, 0x44, 0x01}
	copy(data[offset:], pattern)
	for _, from := range []int64{0, 1, offset, offset + 1} {
		want := offset
		if from > offset {
			want = -1
		}
		if got, err := FindHex(t.Context(), bytes.NewReader(data), int64(len(data)), from, pattern); got != want || err != nil {
			t.Errorf("search from %d = %d, %v; want %d", from, got, err, want)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	source := cancelAfterHexRead{ReaderAt: bytes.NewReader(data), cancel: cancel}
	if _, err := FindHex(ctx, source, int64(len(data)), 0, pattern); !errors.Is(err, context.Canceled) {
		t.Fatalf("search cancellation = %v", err)
	}
}

type cancelAfterHexRead struct {
	io.ReaderAt
	cancel context.CancelFunc
}

func (r cancelAfterHexRead) ReadAt(p []byte, at int64) (int, error) {
	defer r.cancel()
	return r.ReaderAt.ReadAt(p, at)
}

func TestHexCopyLimit(t *testing.T) {
	data := bytes.Repeat([]byte{0x0F}, HexCopyLimit+1)
	reader := bytes.NewReader(data)
	size := int64(len(data))
	if got, err := CopyHex(reader, size, 10, 12); got != "0F 0F" || err != nil {
		t.Fatalf("small copy = %q, %v", got, err)
	}
	if got, err := CopyHex(reader, size, 1, size); len(got) != 3*HexCopyLimit-1 || err != nil {
		t.Fatalf("copy at limit produces %d bytes, %v", len(got), err)
	}
	if _, err := CopyHex(reader, size, 0, size); !errors.Is(err, ErrHexCopyLimit) {
		t.Fatalf("copy above limit = %v", err)
	}
}
