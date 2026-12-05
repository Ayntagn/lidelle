// Package text owns document identity and coordinates in LF-normalized UTF-8.
package text

import (
	"errors"
	"sort"
	"strings"
	"unicode/utf8"
)

type DocID string

type Ref struct {
	Doc      DocID
	Revision uint64
}

// Span is a half-open range of UTF-8 byte offsets.
type Span struct {
	Start int
	End   int
}

func (s Span) Contains(offset int) bool { return s.Start <= offset && offset < s.End }

func (s Span) Encloses(other Span) bool {
	return s.Start <= other.Start && other.End <= s.End
}

// Position uses zero-based lines and columns, with columns in the requested encoding.
type Position struct {
	Line   int
	Column int
}

type Encoding uint8

const (
	UTF8 Encoding = iota
	UTF16
)

var (
	ErrPosition = errors.New("position outside document")
	ErrBoundary = errors.New("position splits a character")
	ErrEncoding = errors.New("unsupported position encoding")
)

// Snapshot is safe to share across workers. Its zero value is an empty document.
type Snapshot struct {
	ref      Ref
	language LanguageID
	uri      string
	source   string
	lines    []int
	wide     []wideRune
}

type wideRune struct {
	byteEnd, unitEnd     int
	byteWidth, unitWidth int
}

// NewSnapshot indexes text whose line endings have already been normalized.
func NewSnapshot(ref Ref, language LanguageID, uri, lfText string) Snapshot {
	s := Snapshot{ref: ref, language: language, uri: uri, source: lfText}
	s.lines = make([]int, 1, 1+strings.Count(lfText, "\n"))
	units := 0
	for offset := 0; offset < len(lfText); {
		b := lfText[offset]
		if b < utf8.RuneSelf {
			offset++
			units++
			if b == '\n' {
				s.lines = append(s.lines, offset)
			}
			continue
		}
		r, width := utf8.DecodeRuneInString(lfText[offset:])
		unitWidth := 1
		if r >= 0x10000 {
			unitWidth = 2
		}
		offset += width
		units += unitWidth
		if width > 1 {
			s.wide = append(s.wide, wideRune{offset, units, width, unitWidth})
		}
	}
	return s
}

// WithIdentity reuses the immutable coordinate index for the same contents.
func (s Snapshot) WithIdentity(ref Ref, uri string) Snapshot {
	s.ref, s.uri = ref, uri
	return s
}

func (s Snapshot) Ref() Ref       { return s.ref }
func (s Snapshot) URI() string    { return s.uri }
func (s Snapshot) Text() string   { return s.source }
func (s Snapshot) LineCount() int { return max(1, len(s.lines)) }
func (s Snapshot) Language() LanguageID {
	if s.language == "" {
		return Plaintext
	}
	return s.language
}

// LineSpan excludes the LF. A trailing LF creates an empty last line.
func (s Snapshot) LineSpan(line int) (Span, bool) {
	if line < 0 || line >= s.LineCount() {
		return Span{}, false
	}
	start, end := 0, len(s.source)
	if len(s.lines) != 0 {
		start = s.lines[line]
		if line+1 < len(s.lines) {
			end = s.lines[line+1] - 1
		}
	}
	return Span{Start: start, End: end}, true
}

func (s Snapshot) LineText(line int) (string, bool) {
	span, ok := s.LineSpan(line)
	return s.source[span.Start:span.End], ok
}

func (s Snapshot) Offset(p Position, enc Encoding) (int, error) {
	span, ok := s.LineSpan(p.Line)
	if !ok || p.Column < 0 || p.Column > span.End-span.Start {
		return 0, ErrPosition
	}
	switch enc {
	case UTF8:
		offset := span.Start + p.Column
		if _, err := s.utf16Offset(offset); err != nil {
			return 0, err
		}
		return offset, nil
	case UTF16:
		start, _ := s.utf16Offset(span.Start)
		end, _ := s.utf16Offset(span.End)
		if p.Column > end-start {
			return 0, ErrPosition
		}
		return s.byteOffset(start + p.Column)
	default:
		return 0, ErrEncoding
	}
}

func (s Snapshot) Position(offset int, enc Encoding) (Position, error) {
	if offset < 0 || offset > len(s.source) {
		return Position{}, ErrPosition
	}
	if enc != UTF8 && enc != UTF16 {
		return Position{}, ErrEncoding
	}
	units, err := s.utf16Offset(offset)
	if err != nil {
		return Position{}, err
	}
	line := max(0, sort.Search(len(s.lines), func(i int) bool { return s.lines[i] > offset })-1)
	span, _ := s.LineSpan(line)
	if enc == UTF8 {
		return Position{Line: line, Column: offset - span.Start}, nil
	}
	start, _ := s.utf16Offset(span.Start)
	return Position{Line: line, Column: units - start}, nil
}

func (s Snapshot) utf16Offset(offset int) (int, error) {
	i := sort.Search(len(s.wide), func(i int) bool { return s.wide[i].byteEnd > offset })
	if i < len(s.wide) && offset > s.wide[i].byteEnd-s.wide[i].byteWidth {
		return 0, ErrBoundary
	}
	if i == 0 {
		return offset, nil
	}
	prev := s.wide[i-1]
	return prev.unitEnd + offset - prev.byteEnd, nil
}

func (s Snapshot) byteOffset(units int) (int, error) {
	i := sort.Search(len(s.wide), func(i int) bool { return s.wide[i].unitEnd > units })
	if i < len(s.wide) && units > s.wide[i].unitEnd-s.wide[i].unitWidth {
		return 0, ErrBoundary
	}
	if i == 0 {
		return units, nil
	}
	prev := s.wide[i-1]
	return prev.byteEnd + units - prev.unitEnd, nil
}
