package search

import (
	"bytes"
	"context"
	"io"
	"os"
	"runtime"
	"sync"
)

const fileScanBlock = 512 << 10

// Keep concurrent workspace searches from multiplying the read-ahead
// buffers. Other files continue through the streaming scanner.
var parallelFile = make(chan struct{}, 1)

type fileScanBlockResult struct {
	data     []byte
	matches  []Match
	size     int
	lines    int
	column   int
	fallback bool
	err      error
}

// ScanFile visits matches in a regular file of the given size, from byte
// zero. Large ASCII files can scan in parallel. A chunk that needs the
// streaming scanner hands off at its first normalized byte offset.
func (p Literal) ScanFile(ctx context.Context, file *os.File, size int64, opts ScanOptions, visit func(Match) bool) error {
	stream := func() error {
		return p.Scan(ctx, io.NewSectionReader(file, 0, size), opts, visit)
	}
	if size < 4<<20 || int64(int(size)) != size || runtime.GOMAXPROCS(0) < 2 ||
		len(p.query) == 0 || len(p.query) > 64 || !isASCIIText(p.query) ||
		bytes.ContainsAny(p.query, "\r\n") || hasOverlap(p.query) {
		return stream()
	}
	select {
	case parallelFile <- struct{}{}:
		defer func() { <-parallelFile }()
	default:
		return stream()
	}
	processed, err := p.scanFileBlocks(ctx, file, int(size), opts, visit)
	if err != nil || processed < 0 {
		return err
	}
	// The streaming scan has to see the preceding text for word boundaries,
	// line positions and non-overlapping matches.
	return p.Scan(ctx, io.NewSectionReader(file, 0, size), opts, func(m Match) bool {
		return m.Start < processed || visit(m)
	})
}

// A match that straddles a boundary can otherwise change which
// non-overlapping matches a serial scan would choose in the next block.
func hasOverlap(query []byte) bool {
	for i := 1; i < len(query); i++ {
		if bytes.Equal(query[i:], query[:len(query)-i]) {
			return true
		}
	}
	return false
}

func (p Literal) scanFileBlocks(ctx context.Context, file *os.File, size int, opts ScanOptions, visit func(Match) bool) (int, error) {
	const margin = previewBytes + 64
	workers := min(runtime.GOMAXPROCS(0), 6)
	results := make([]fileScanBlockResult, workers)
	for i := range results {
		results[i].data = make([]byte, fileScanBlock+2*margin)
	}
	position, line, column := 0, 0, 0
	for offset := 0; offset < size; offset += min(size-offset, workers*fileScanBlock) {
		if err := ctx.Err(); err != nil {
			return -1, err
		}
		count := min(workers, (size-offset-1)/fileScanBlock+1)
		var group sync.WaitGroup
		for i := range count {
			begin := offset + i*fileScanBlock
			result := &results[i]
			group.Go(func() {
				left := max(0, begin-margin)
				end := begin + min(size-begin, fileScanBlock)
				right := end + min(size-end, margin)
				data := result.data[:right-left]
				_, result.err = file.ReadAt(data, int64(left))
				if result.err == nil {
					p.scanASCIIBlock(result, data, begin-left, end-left, opts)
				}
			})
		}
		group.Wait()
		for i := range results[:count] {
			result := &results[i]
			if result.err == io.EOF || result.fallback {
				return position, nil
			}
			if result.err != nil {
				return -1, result.err
			}
			for _, match := range result.matches {
				if err := ctx.Err(); err != nil {
					return -1, err
				}
				if opts.Preview {
					if match.Line == 0 {
						match.Column += column
					}
					match.Line += line
				}
				match.Start += position
				match.End += position
				if !visit(match) {
					return -1, ctx.Err()
				}
			}
			position += result.size
			line += result.lines
			if result.lines == 0 {
				column += result.column
			} else {
				column = result.column
			}
		}
	}
	return -1, ctx.Err()
}

func (p Literal) scanASCIIBlock(result *fileScanBlockResult, data []byte, begin, end int, opts ScanOptions) {
	clear(result.matches)
	result.matches = result.matches[:0]
	result.lines, result.column = 0, 0
	result.fallback = !isASCIIText(data)
	if result.fallback {
		return
	}
	if (opts.NormalizeCR || opts.NormalizeCRLF) && bytes.IndexByte(data, '\r') >= 0 {
		data, begin, end = normalizeFileBlock(data, begin, end, opts.NormalizeCR)
	}
	result.size = end - begin
	line, col, at := 0, 0, begin
	for walk := begin; walk < end; {
		start, stop := p.index(data[walk:], false)
		if start < 0 || walk+start >= end {
			break
		}
		start, stop = walk+start, walk+stop
		walk = start + 1
		if p.wholeWord && !wordBoundaries(data, start, stop, false) {
			continue
		}
		walk = stop
		if len(result.matches) == 256 {
			// Dense files are cheaper to visit as a stream, especially
			// for callers that stop after the first few results.
			result.fallback = true
			return
		}
		match := Match{Start: start - begin, End: stop - begin, Text: data[start:stop]}
		if opts.Preview {
			line, col = advanceASCII(data[at:start], line, col)
			at = start
			match.Line, match.Column = line, col
			lineStart := max(0, start-col)
			if line == 0 && begin > 0 {
				lineStart = start - min(start, previewBytes)
				lineStart += bytes.LastIndexByte(data[lineStart:start], '\n') + 1
			}
			match.Before, match.Hit, match.After = excerpt(data, lineStart, start, stop)
		}
		result.matches = append(result.matches, match)
	}
	if opts.Preview {
		result.lines, result.column = advanceASCII(data[at:end], line, col)
	}
}

// Normalize the margins separately so each block can report its length in
// normalized bytes. Both neighbors assign a split CRLF to the later block.
func normalizeFileBlock(data []byte, begin, end int, loneCR bool) ([]byte, int, int) {
	if begin > 0 && data[begin-1] == '\r' && data[begin] == '\n' {
		begin--
	}
	if end < len(data) && data[end-1] == '\r' && data[end] == '\n' {
		end--
	}
	left := len(NormalizeEOL(data[:begin], loneCR))
	middle := left + copy(data[left:], NormalizeEOL(data[begin:end], loneCR))
	right := middle + copy(data[middle:], NormalizeEOL(data[end:], loneCR))
	return data[:right], left, middle
}

func advanceASCII(data []byte, line, col int) (int, int) {
	if n := bytes.Count(data, []byte{'\n'}); n > 0 {
		return line + n, len(data) - 1 - bytes.LastIndexByte(data, '\n')
	}
	return line, col + len(data)
}
