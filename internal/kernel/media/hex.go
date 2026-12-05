package media

import (
	"bytes"
	"container/list"
	"context"
	"errors"
	"io"
)

const (
	HexPageSize    = 64 << 10
	HexCachePages  = 8
	HexBytesPerRow = 16
	HexCopyLimit   = 1 << 20
)

var (
	ErrHexRange     = errors.New("hex offset outside the file")
	ErrHexCopyLimit = errors.New("hex copy exceeds the byte limit")
)

const hexDigits = "0123456789ABCDEF"

// HexPages reads 16-byte rows through a bounded LRU. The source must stay
// unchanged for the lifetime of the cache. Use the reader directly for
// searches and copies so they never evict the pages the user is viewing.
type HexPages struct {
	source io.ReaderAt
	size   int64
	pages  map[int64]*list.Element
	recent list.List
}

type hexPage struct {
	number int64
	bytes  []byte
}

func NewHexPages(source io.ReaderAt, size int64) *HexPages {
	return &HexPages{source: source, size: size, pages: make(map[int64]*list.Element, HexCachePages)}
}

func (p *HexPages) Row(row int64) ([]byte, error) {
	if row < 0 || row >= hexRowCount(p.size) {
		return nil, ErrHexRange
	}
	offset := row * HexBytesPerRow
	page, err := p.page(offset / HexPageSize)
	if err != nil {
		return nil, err
	}
	start := int(offset % HexPageSize)
	return page[start:min(start+HexBytesPerRow, len(page))], nil
}

func hexRowCount(size int64) int64 {
	if size <= 0 {
		return 0
	}
	return (size-1)/HexBytesPerRow + 1
}

func (p *HexPages) page(number int64) ([]byte, error) {
	if found := p.pages[number]; found != nil {
		p.recent.MoveToFront(found)
		return found.Value.(hexPage).bytes, nil
	}
	offset := number * HexPageSize
	data := make([]byte, min(int64(HexPageSize), p.size-offset))
	if err := hexReadAt(p.source, data, offset); err != nil {
		return nil, err
	}
	if p.recent.Len() == HexCachePages {
		evict := p.recent.Back()
		delete(p.pages, evict.Value.(hexPage).number)
		p.recent.Remove(evict)
	}
	p.pages[number] = p.recent.PushFront(hexPage{number, data})
	return data, nil
}

// FindHex returns the next exact byte match from offset, or -1 if none
// exists. Overlapping the read windows covers matches at page boundaries.
func FindHex(ctx context.Context, source io.ReaderAt, size, offset int64, pattern []byte) (int64, error) {
	if offset < 0 || offset > size || len(pattern) == 0 || len(pattern) > HexPageSize {
		return -1, ErrHexRange
	}
	if err := ctx.Err(); err != nil {
		return -1, err
	}
	if size-offset < int64(len(pattern)) {
		return -1, nil
	}
	overlap := len(pattern) - 1
	buf := make([]byte, HexPageSize+overlap)
	for tail := 0; offset < size; {
		if err := ctx.Err(); err != nil {
			return -1, err
		}
		count := int(min(int64(HexPageSize), size-offset))
		if err := hexReadAt(source, buf[tail:tail+count], offset); err != nil {
			return -1, err
		}
		if err := ctx.Err(); err != nil {
			return -1, err
		}
		if at := bytes.Index(buf[:tail+count], pattern); at >= 0 {
			return offset - int64(tail) + int64(at), nil
		}
		available := tail + count
		tail = min(overlap, available)
		copy(buf[:tail], buf[available-tail:available])
		offset += int64(count)
	}
	return -1, nil
}

// CopyHex formats the half-open range [start, end) as spaced hex bytes.
func CopyHex(source io.ReaderAt, size, start, end int64) (string, error) {
	if start < 0 || end < start || end > size {
		return "", ErrHexRange
	}
	length := end - start
	if length == 0 {
		return "", nil
	}
	if length > HexCopyLimit {
		return "", ErrHexCopyLimit
	}
	data := make([]byte, length)
	if err := hexReadAt(source, data, start); err != nil {
		return "", err
	}
	encoded := make([]byte, 3*len(data)-1)
	for i, b := range data {
		if i > 0 {
			encoded[3*i-1] = ' '
		}
		encoded[3*i], encoded[3*i+1] = hexDigits[b>>4], hexDigits[b&15]
	}
	return string(encoded), nil
}

func hexReadAt(source io.ReaderAt, p []byte, offset int64) error {
	n, err := source.ReadAt(p, offset)
	if n == len(p) && errors.Is(err, io.EOF) {
		return nil
	}
	if n != len(p) && err == nil {
		return io.ErrUnexpectedEOF
	}
	return err
}
