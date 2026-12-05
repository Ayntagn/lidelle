package search

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"math/bits"
	"sync"
	"unicode"
	"unicode/utf8"
)

const (
	blockSize    = 128 << 10
	MaxLiteral   = blockSize / 4
	previewBytes = 240
)

var ErrBinary = errors.New("search source is not UTF-8 text")

var blocks = sync.Pool{New: func() any { return new([blockSize]byte) }}

// Literal is a compiled query. It can be reused across files and goroutines.
type Literal struct {
	query           []byte
	fold, wholeWord bool
	anchor          int
	foldK, foldS    bool
	runes           []rune
	unicodeSkips    []int
	asciiSkips      []int
}

// CompileLiteral returns false when the query is empty or cannot be streamed.
func CompileLiteral(query string, matchCase, wholeWord bool) (Literal, bool) {
	if query == "" || len(query) > MaxLiteral || !utf8.ValidString(query) {
		return Literal{}, false
	}
	p := Literal{query: []byte(query), fold: !matchCase, wholeWord: wholeWord}
	if !p.fold {
		return p, true
	}
	for i, c := range p.query {
		if c >= utf8.RuneSelf {
			p.anchor = -1
			break
		}
		c = foldASCII(c)
		p.query[i] = c
		p.foldK = p.foldK || c == 'k'
		p.foldS = p.foldS || c == 's'
		if c < 'a' || c > 'z' {
			p.anchor = i // bytes with no case variant can use IndexByte
		}
	}
	if p.anchor < 0 || p.foldK || p.foldS {
		for _, r := range query {
			p.runes = append(p.runes, foldRune(r))
		}
		p.unicodeSkips = prefixSkips(p.runes)
	}
	if p.anchor >= 0 && len(p.query) > 64 {
		p.asciiSkips = prefixSkips(p.query)
	}
	return p, true
}

type ScanOptions struct {
	StripBOM, NormalizeCRLF, NormalizeCR bool
	Preview                              bool
}

// Match spans normalized bytes, with zero-based line and rune column when
// previews are enabled. Byte slices are valid only during the visitor call.
type Match struct {
	Start, End               int
	Line, Column             int
	Before, Text, Hit, After []byte
}

// Scan reads one pooled block at a time. Return false from visit to stop.
func (p Literal) Scan(ctx context.Context, input io.Reader, opts ScanOptions, visit func(Match) bool) error {
	if len(p.query) == 0 {
		return ctx.Err()
	}
	block := blocks.Get().(*[blockSize]byte)
	defer blocks.Put(block)
	pending, offset, next := 0, 0, 0
	line, col := 0, 0
	var trailingCR, previousWord bool
	overlap := len(p.query) + utf8.UTFMax
	if p.anchor < 0 || p.foldK || p.foldS {
		overlap = 3*len(p.query) + utf8.UTFMax
	}
	if opts.Preview {
		overlap += previewBytes
	}
	for first := true; ; first = false {
		if err := ctx.Err(); err != nil {
			return err
		}
		n, err := io.ReadFull(input, block[pending:])
		eof := err == io.EOF || err == io.ErrUnexpectedEOF
		if err != nil && !eof {
			return err
		}
		rawStart := pending
		if trailingCR {
			rawStart--
		}
		raw := block[rawStart : pending+n]
		if first && opts.StripBOM {
			raw = bytes.TrimPrefix(raw, []byte("\xef\xbb\xbf"))
		}
		trailingCR = false
		if opts.NormalizeCR || opts.NormalizeCRLF {
			trailingCR = !eof && len(raw) > 0 && raw[len(raw)-1] == '\r'
			if trailingCR {
				raw = raw[:len(raw)-1]
			}
			raw = normalizeEOL(raw, opts.NormalizeCR)
		}
		end := rawStart + copy(block[rawStart:], raw)
		available := end
		if trailingCR {
			block[available] = '\r'
			available++
		}
		data := block[:end]
		valid := len(data)
		if !eof {
			valid = completeUTF8(data)
		}
		if !utf8.Valid(data[:valid]) || bytes.IndexByte(data[:valid], 0) >= 0 {
			return ErrBinary
		}
		cut := valid
		if !eof {
			cut = completeUTF8(data[:max(0, valid-overlap)])
			if opts.Preview {
				// Keep the line containing the cut when it fits. This
				// gives the next block the complete preview on that line.
				if last := bytes.LastIndexByte(data[:cut], '\n'); last >= 0 && last >= cut-blockSize/8 {
					cut = last + 1
				}
			}
		}

		unicodeFold := p.anchor < 0 ||
			p.foldK && bytes.Contains(data[:valid], []byte("K")) ||
			p.foldS && bytes.Contains(data[:valid], []byte("ſ"))
		walk, at, lineStart := max(0, next-offset), 0, 0
		for walk < cut {
			start, end := p.index(data[walk:valid], unicodeFold)
			if start < 0 || walk+start >= cut {
				break
			}
			start, end = walk+start, walk+end
			if p.wholeWord && !wordBoundaries(data[:valid], start, end, previousWord) {
				_, size := utf8.DecodeRune(data[start:])
				walk = start + size
				continue
			}
			walk, next = end, offset+end
			if err := ctx.Err(); err != nil {
				return err
			}
			m := Match{Start: offset + start, End: offset + end, Text: data[start:end]}
			if opts.Preview {
				line, col = advance(data[at:start], line, col)
				if i := bytes.LastIndexByte(data[at:start], '\n'); i >= 0 {
					lineStart = at + i + 1
				}
				at = start
				m.Line, m.Column = line, col
				m.Before, m.Hit, m.After = excerpt(data[:valid], lineStart, start, end)
			}
			if !visit(m) {
				return nil
			}
		}
		if eof {
			return ctx.Err()
		}
		if cut > 0 {
			previousWord = wordByte(data[cut-1])
			if opts.Preview {
				line, col = advance(data[at:cut], line, col)
			}
		}
		offset += cut
		pending = copy(block[:], block[cut:available])
	}
}

func advance(data []byte, line, col int) (int, int) {
	if n := bytes.Count(data, []byte{'\n'}); n > 0 {
		return line + n, utf8.RuneCount(data[bytes.LastIndexByte(data, '\n')+1:])
	}
	return line, col + utf8.RuneCount(data)
}

func excerpt(data []byte, lineStart, start, end int) (before, hit, after []byte) {
	left := max(lineStart, start-previewBytes)
	for left < start && !utf8.RuneStart(data[left]) {
		left++
	}
	if i := bytes.IndexByte(data[start:end], '\n'); i >= 0 {
		return data[left:start], data[start : start+i], nil
	}
	right := min(len(data), end+previewBytes)
	if i := bytes.IndexByte(data[end:right], '\n'); i >= 0 {
		right = end + i
	}
	for right < len(data) && right > end && !utf8.RuneStart(data[right]) {
		right--
	}
	return data[left:start], data[start:end], data[end:right]
}

func wordByte(b byte) bool {
	return b == '_' || b >= '0' && b <= '9' || foldASCII(b) >= 'a' && foldASCII(b) <= 'z'
}

func wordBoundaries(data []byte, start, end int, previous bool) bool {
	if start > 0 {
		previous = wordByte(data[start-1])
	}
	next := end < len(data) && wordByte(data[end])
	return previous != wordByte(data[start]) && next != wordByte(data[end-1])
}

// normalizeEOL removes the second CRLF byte. A lone CR becomes LF only
// when that is the source's line convention.
func normalizeEOL(data []byte, loneCR bool) []byte {
	first := bytes.IndexByte(data, '\r')
	if first < 0 {
		return data
	}
	out := first
	for i := first; i < len(data); i++ {
		c := data[i]
		if c == '\r' {
			if i+1 < len(data) && data[i+1] == '\n' {
				c, i = '\n', i+1
			} else if loneCR {
				c = '\n'
			}
		}
		data[out] = c
		out++
	}
	return data[:out]
}

func completeUTF8(data []byte) int {
	if len(data) == 0 || data[len(data)-1] < utf8.RuneSelf {
		return len(data)
	}
	start := len(data) - 1
	for start > 0 && len(data)-start < utf8.UTFMax && !utf8.RuneStart(data[start]) {
		start--
	}
	if !utf8.FullRune(data[start:]) {
		return start
	}
	return len(data)
}

func foldASCII(c byte) byte {
	if c >= 'A' && c <= 'Z' {
		return c | 0x20
	}
	return c
}

func foldRune(r rune) rune {
	switch r {
	case 'K':
		return 'k'
	case 'ſ':
		return 's'
	}
	if r < utf8.RuneSelf {
		return rune(foldASCII(byte(r)))
	}
	for {
		next := unicode.SimpleFold(r)
		if next <= r {
			return next
		}
		r = next
	}
}

func prefixSkips[T comparable](pattern []T) []int {
	skips := make([]int, len(pattern))
	matched := 0
	for i := 1; i < len(pattern); i++ {
		matched = extendPrefix(pattern, skips, matched, pattern[i])
		skips[i] = matched
	}
	return skips
}

func extendPrefix[T comparable](pattern []T, skips []int, matched int, next T) int {
	for matched > 0 && pattern[matched] != next {
		matched = skips[matched-1]
	}
	if pattern[matched] == next {
		matched++
	}
	return matched
}

func indexFoldASCII(data []byte, letter byte) int {
	const ones = 0x0101010101010101
	const high = 0x8080808080808080
	needle := uint64(letter) * ones
	i := 0
	for len(data)-i >= 8 {
		v := binary.LittleEndian.Uint64(data[i:])
		v = (v | 0x2020202020202020) ^ needle
		if matches := (v - ones) &^ v & high; matches != 0 {
			return i + bits.TrailingZeros64(matches)/8
		}
		i += 8
	}
	for ; i < len(data); i++ {
		if data[i]|0x20 == letter {
			return i
		}
	}
	return -1
}

func (p Literal) index(data []byte, unicodeFold bool) (start, end int) {
	if !p.fold {
		start = bytes.Index(data, p.query)
		return start, start + len(p.query)
	}
	if unicodeFold {
		return p.indexUnicode(data)
	}
	if p.asciiSkips != nil {
		matched := 0
		for i, got := range data {
			matched = extendPrefix(p.query, p.asciiSkips, matched, foldASCII(got))
			if matched == len(p.query) {
				return i + 1 - matched, i + 1
			}
		}
		return -1, -1
	}
	last, anchor := len(data)-len(p.query), p.query[p.anchor]
	for start = 0; start <= last; start++ {
		targets := data[start+p.anchor : last+p.anchor+1]
		var skip int
		if anchor >= 'a' && anchor <= 'z' {
			skip = indexFoldASCII(targets, anchor)
		} else {
			skip = bytes.IndexByte(targets, anchor)
		}
		if skip < 0 {
			break
		}
		start += skip
		candidate := data[start : start+len(p.query)]
		i := 0
		for i < len(candidate) && foldASCII(candidate[i]) == p.query[i] {
			i++
		}
		if i == len(candidate) {
			return start, start + len(candidate)
		}
	}
	return -1, -1
}

func (p Literal) indexUnicode(data []byte) (int, int) {
	matched := 0
	for i := 0; i < len(data); {
		r, width := utf8.DecodeRune(data[i:])
		i += width
		matched = extendPrefix(p.runes, p.unicodeSkips, matched, foldRune(r))
		if matched == len(p.runes) {
			start := i
			for range matched {
				_, size := utf8.DecodeLastRune(data[:start])
				start -= size
			}
			return start, i
		}
	}
	return -1, -1
}
