package pagedtext

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"sort"
	"sync"
	"unicode/utf8"
)

const blocksPerAnchor = (1 << 20) / pageBlockBytes

const (
	metricBytes = iota
	metricUTF8
	metricUTF16
	metricLines
)

type textMetrics struct {
	bytes, utf8, utf16, lines int64
}

func (m textMetrics) add(n textMetrics) textMetrics {
	return textMetrics{m.bytes + n.bytes, m.utf8 + n.utf8, m.utf16 + n.utf16, m.lines + n.lines}
}

func (m textMetrics) sub(n textMetrics) textMetrics {
	return textMetrics{m.bytes - n.bytes, m.utf8 - n.utf8, m.utf16 - n.utf16, m.lines - n.lines}
}

func (m textMetrics) get(kind int) int64 {
	switch kind {
	case metricUTF8:
		return m.utf8
	case metricUTF16:
		return m.utf16
	case metricLines:
		return m.lines
	default:
		return m.bytes
	}
}

type blockMetrics struct {
	bytes, utf8, utf16, lines uint16
}

func (b blockMetrics) full() textMetrics {
	return textMetrics{int64(b.bytes), int64(b.utf8), int64(b.utf16), int64(b.lines)}
}

type sourceIndex struct {
	reader     io.ReaderAt
	start, end int64

	mu       sync.Mutex
	blocks   []blockMetrics
	anchors  []textMetrics
	scanned  textMetrics
	building *indexBuild
}

type indexBuffer [indexBatchBytes + 2*utf8.UTFMax]byte

var indexBuffers = sync.Pool{New: func() any { return new(indexBuffer) }}
var lookupBuffers = sync.Pool{New: func() any { return new([pageBlockBytes + utf8.UTFMax]byte) }}

func (i *sourceIndex) build(ctx context.Context) error {
	return i.ensure(ctx, metricBytes, i.end-i.start, i.end-i.start)
}

func (i *sourceIndex) ensure(ctx context.Context, kind int, goal, capBytes int64) error {
	var buffer *indexBuffer
	defer func() {
		if buffer != nil {
			indexBuffers.Put(buffer)
		}
	}()
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		i.mu.Lock()
		if i.scanned.get(kind) >= goal || i.scanned.bytes >= capBytes {
			i.mu.Unlock()
			return nil
		}
		if build := i.building; build != nil {
			if build.notify == nil {
				build.notify = make(chan struct{})
			}
			notify := build.notify
			i.mu.Unlock()
			select {
			case <-notify:
			case <-ctx.Done():
				return ctx.Err()
			}
			continue
		}
		if buffer == nil {
			buffer = indexBuffers.Get().(*indexBuffer)
		}
		err := i.scan(buffer[:])
		i.mu.Unlock()
		if err != nil {
			return err
		}
	}
}

// scan reads a batch but keeps only one eight-byte summary per 32 KiB.
func (i *sourceIndex) scan(buffer []byte) error {
	remaining := i.end - i.start - i.scanned.bytes
	n := min(int64(indexBatchBytes), remaining)
	data := buffer[:min(n+utf8.UTFMax, remaining)]
	if err := readAt(i.reader, data, i.start+i.scanned.bytes); err != nil {
		return err
	}
	for start := 0; start < int(n); {
		end := boundaryIn(data, min(start+pageBlockBytes, int(n)))
		if end <= start {
			return ErrInvalidUTF8
		}
		metrics := measure(data[start:end])
		i.record(blockMetrics{
			bytes: uint16(metrics.bytes), utf8: uint16(metrics.utf8),
			utf16: uint16(metrics.utf16), lines: uint16(metrics.lines),
		})
		if end < int(n) && int(n)-end < utf8.UTFMax {
			break
		}
		start = end
	}
	return nil
}

func (i *sourceIndex) record(metric blockMetrics) {
	if len(i.blocks)%blocksPerAnchor == 0 {
		i.anchors = append(i.anchors, i.scanned)
	}
	i.blocks = append(i.blocks, metric)
	i.scanned = i.scanned.add(metric.full())
}

// locate seeks the earliest byte boundary at the requested coordinate.
// A coordinate in the middle of a UTF-8 character or surrogate rounds down.
func (i *sourceIndex) locate(ctx context.Context, kind int, goal, capBytes int64) (textMetrics, error) {
	if goal == 0 || capBytes == 0 {
		return textMetrics{}, nil
	}
	if err := i.ensure(ctx, kind, goal, capBytes); err != nil {
		return textMetrics{}, err
	}
	i.mu.Lock()
	anchor := sort.Search(len(i.anchors), func(k int) bool {
		return i.anchors[k].get(kind) >= goal || i.anchors[k].bytes >= capBytes
	})
	anchor = max(0, anchor-1)
	point := i.anchors[anchor]
	for _, summary := range i.blocks[anchor*blocksPerAnchor:] {
		block := summary.full()
		end := point.add(block)
		if end.get(kind) >= goal || end.bytes >= capBytes {
			i.mu.Unlock()
			if kind == metricBytes && end.bytes == goal && goal <= capBytes {
				return end, nil
			}
			buffer := lookupBuffers.Get().(*[pageBlockBytes + utf8.UTFMax]byte)
			defer lookupBuffers.Put(buffer)
			data := buffer[:min(block.bytes, capBytes-point.bytes)]
			if err := readAt(i.reader, data, i.start+point.bytes); err != nil {
				return textMetrics{}, err
			}
			part := measureUntil(data, kind, goal-point.get(kind))
			return point.add(part), nil
		}
		point = end
	}
	i.mu.Unlock()
	return point, nil
}

func (i *sourceIndex) at(ctx context.Context, off int64) (textMetrics, error) {
	n := off - i.start
	return i.locate(ctx, metricBytes, n, n)
}

func measure(data []byte) textMetrics {
	if metrics, ok := asciiMetrics(data); ok {
		return metrics
	}
	return measureUntil(data, metricBytes, int64(len(data)))
}

func asciiBytes(data []byte) bool {
	const highBits = 0x8080808080808080
	for len(data) >= 32 {
		word := binary.LittleEndian.Uint64(data) | binary.LittleEndian.Uint64(data[8:]) |
			binary.LittleEndian.Uint64(data[16:]) | binary.LittleEndian.Uint64(data[24:])
		if word&highBits != 0 {
			return false
		}
		data = data[32:]
	}
	for _, b := range data {
		if b >= utf8.RuneSelf {
			return false
		}
	}
	return true
}

func measureUntil(data []byte, kind int, goal int64) textMetrics {
	if goal <= 0 {
		return textMetrics{}
	}
	if bytes.IndexByte(data, '\r') < 0 && asciiBytes(data) {
		var n, lines int64
		if kind == metricLines {
			rest := data
			for lines < goal {
				next := bytes.IndexByte(rest, '\n')
				if next < 0 {
					n = int64(len(data))
					break
				}
				n += int64(next + 1)
				rest = rest[next+1:]
				lines++
			}
		} else {
			n = min(goal, int64(len(data)))
			lines = int64(bytes.Count(data[:n], []byte{'\n'}))
		}
		return textMetrics{n, n, n, lines}
	}
	var result textMetrics
	for n := 0; n < len(data) && result.get(kind) < goal; {
		unit := textMetrics{bytes: 1, utf8: 1, utf16: 1}
		switch data[n] {
		case '\r':
			if n+1 < len(data) && data[n+1] == '\n' {
				unit.bytes = 2
			}
			unit.lines = 1
		case '\n':
			unit.lines = 1
		default:
			if data[n] >= utf8.RuneSelf {
				r, size := utf8.DecodeRune(data[n:])
				unit.bytes, unit.utf8 = int64(size), int64(size)
				if r > 0xffff {
					unit.utf16 = 2
				}
			}
		}
		if result.get(kind)+unit.get(kind) > goal {
			break
		}
		result = result.add(unit)
		n += int(unit.bytes)
	}
	return result
}

func (c *pageCapture) metricAt(ctx context.Context, off int64) (textMetrics, error) {
	remaining := off - c.state.start()
	if remaining < 0 || remaining > c.state.length() {
		return textMetrics{}, ErrPageRange
	}
	var total textMetrics
	for _, piece := range c.state.pieces {
		if remaining == 0 {
			break
		}
		if err := ctx.Err(); err != nil {
			return textMetrics{}, err
		}
		part := min(remaining, piece.length)
		if piece.added != "" {
			total = total.add(measure([]byte(piece.added[:part])))
		} else {
			before, err := c.index.at(ctx, piece.start)
			if err != nil {
				return textMetrics{}, err
			}
			after, err := c.index.at(ctx, piece.start+part)
			if err != nil {
				return textMetrics{}, err
			}
			total = total.add(after.sub(before))
		}
		remaining -= part
	}
	return total, nil
}

func (c *pageCapture) offset(ctx context.Context, kind int, goal int64) (int64, error) {
	if goal < 0 {
		return 0, ErrPageRange
	}
	physical := c.state.start()
	if goal == 0 {
		return physical, nil
	}
	for _, piece := range c.state.pieces {
		if err := ctx.Err(); err != nil {
			return 0, err
		}
		var part textMetrics
		var found bool
		if piece.added != "" {
			part = measureUntil([]byte(piece.added), kind, goal)
			found = part.bytes < piece.length
		} else {
			before, err := c.index.at(ctx, piece.start)
			if err != nil {
				return 0, err
			}
			after, err := c.index.locate(ctx, kind, goal+before.get(kind), piece.start+piece.length-c.index.start)
			if err != nil {
				return 0, err
			}
			part = after.sub(before)
			found = part.bytes < piece.length
		}
		physical += part.bytes
		goal -= part.get(kind)
		if goal == 0 || found {
			return physical, nil
		}
	}
	return 0, ErrPageRange
}

func (p *Paged) BuildIndex(ctx context.Context) (int64, error) {
	c, err := p.capture()
	if err != nil {
		return 0, err
	}
	defer c.Close()
	if err := c.source.check(); err != nil {
		return 0, err
	}
	point, err := c.metricAt(ctx, c.state.size())
	if err != nil {
		return 0, err
	}
	return point.lines + 1, c.source.check()
}

func (p *Paged) LineOffset(ctx context.Context, line int64) (int64, error) {
	return p.offset(ctx, metricLines, line)
}

// PhysicalOffset maps a global normalized UTF-8 byte boundary to disk bytes.
func (p *Paged) PhysicalOffset(ctx context.Context, offset int64) (int64, error) {
	return p.offset(ctx, metricUTF8, offset)
}

func (p *Paged) offset(ctx context.Context, kind int, value int64) (int64, error) {
	if err := ctx.Err(); err != nil {
		return 0, err
	}
	c, err := p.capture()
	if err != nil {
		return 0, err
	}
	defer c.Close()
	if err := c.source.check(); err != nil {
		return 0, err
	}
	off, err := c.offset(ctx, kind, value)
	if err != nil {
		return 0, err
	}
	return off, c.source.check()
}

func (p *Paged) NormalizedOffset(ctx context.Context, off int64) (int64, error) {
	_, _, point, err := p.position(ctx, off)
	return point.utf8, err
}

// Position returns the zero-based line and its physical byte column.
func (p *Paged) Position(ctx context.Context, off int64) (line, column int64, err error) {
	physical, start, point, err := p.position(ctx, off)
	return point.lines, physical - start.bytes, err
}

// UTF16Position returns the zero-based line and its UTF-16 code unit column.
func (p *Paged) UTF16Position(ctx context.Context, off int64) (line, column int64, err error) {
	_, start, point, err := p.position(ctx, off)
	return point.lines, point.utf16 - start.utf16, err
}

// Coordinates returns the line, byte column, UTF-16 column and normalized
// UTF-8 offset for a physical offset. It resolves the line start once.
func (p *Paged) Coordinates(ctx context.Context, off int64) (line, column, utf16Column, normalized int64, err error) {
	physical, start, point, err := p.position(ctx, off)
	return point.lines, physical - start.bytes, point.utf16 - start.utf16, point.utf8, err
}

func (p *Paged) position(ctx context.Context, off int64) (int64, textMetrics, textMetrics, error) {
	c, err := p.capture()
	if err != nil {
		return 0, textMetrics{}, textMetrics{}, err
	}
	defer c.Close()
	if err := c.source.check(); err != nil {
		return 0, textMetrics{}, textMetrics{}, err
	}
	if off < 0 || off > c.state.size() {
		return 0, textMetrics{}, textMetrics{}, ErrPageRange
	}
	physical, err := c.precedingBoundary(off)
	if err != nil {
		return 0, textMetrics{}, textMetrics{}, err
	}
	point, err := c.metricAt(ctx, physical)
	if err != nil {
		return 0, textMetrics{}, textMetrics{}, err
	}
	start, err := c.offset(ctx, metricLines, point.lines)
	if err != nil {
		return 0, textMetrics{}, textMetrics{}, err
	}
	base, err := c.metricAt(ctx, start)
	if err != nil {
		return 0, textMetrics{}, textMetrics{}, err
	}
	return physical - c.state.start(), base, point, c.source.check()
}
