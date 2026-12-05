package search

import (
	"context"
	"errors"
	"reflect"
	"regexp"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestStreamLiteralMatchesRegexp(t *testing.T) {
	// The third line is larger than the read block. Mounting a match
	// close to the block seam tests overlap as well as rune columns.
	prefix := "héllo HELLO héllo\nKelvin Kelvin miſs mis\naaa a_x a#x\n"
	source := prefix + strings.Repeat("é", blockSize/2-5) + " END of LongLine\nEnd of LongLine\n"
	for _, query := range []string{"a", "aa", "a#", "hello", "héllo", "kelvin", "mis", "end of longline", "\nEnd of", "é END"} {
		for _, word := range []bool{false, true} {
			literal, ok := CompileLiteral(query, false, word)
			if !ok {
				t.Fatal("could not compile", query)
			}
			expr := regexp.QuoteMeta(query)
			if word {
				expr = `\b` + expr + `\b`
			}
			want := regexp.MustCompile("(?i)"+expr).FindAllStringIndex(source, -1)
			var got [][]int
			err := literal.Scan(t.Context(), strings.NewReader(source), ScanOptions{Preview: true}, func(m Match) bool {
				got = append(got, []int{m.Start, m.End})
				if string(m.Text) != source[m.Start:m.End] {
					t.Errorf("%q: result %q does not match source", query, m.Text)
				}
				before := source[:m.Start]
				if m.Line != strings.Count(before, "\n") ||
					m.Column != utf8.RuneCountInString(before[strings.LastIndexByte(before, '\n')+1:]) {
					t.Errorf("%q: line and column %+v do not match source", query, m)
				}
				if len(m.Before) > previewBytes || len(m.After) > previewBytes ||
					!utf8.Valid(m.Before) || !utf8.Valid(m.After) {
					t.Errorf("%q: invalid preview", query)
				}
				return true
			})
			if err != nil || !reflect.DeepEqual(got, want) {
				t.Errorf("%q whole word %t: %v, %v; want %v", query, word, got, err, want)
			}
		}
	}
}

func TestStreamCRLFAtReadBoundary(t *testing.T) {
	for _, suffix := range []string{"\nFOO", "FOO", ""} {
		raw := "\xef\xbb\xbf" + strings.Repeat("x", blockSize-4) + "\r" + suffix
		for _, loneCR := range []bool{false, true} {
			normalized := strings.ReplaceAll(raw[3:], "\r\n", "\n")
			if loneCR {
				normalized = strings.ReplaceAll(normalized, "\r", "\n")
			}
			for _, query := range []string{"x\nfoo", "\r", "foo", "x\n"} {
				lit, _ := CompileLiteral(query, false, false)
				var hits [][]int
				err := lit.Scan(t.Context(), strings.NewReader(raw), ScanOptions{
					StripBOM: true, NormalizeCRLF: true, NormalizeCR: loneCR, Preview: true,
				}, func(m Match) bool {
					hits = append(hits, []int{m.Start, m.End})
					return true
				})
				want := regexp.MustCompile("(?i)"+regexp.QuoteMeta(query)).FindAllStringIndex(normalized, -1)
				if err != nil || !reflect.DeepEqual(hits, want) {
					t.Errorf("suffix %q, lone CR %t, query %q: %v, %v; want %v", suffix, loneCR, query, hits, err, want)
				}
			}
		}
	}
}

func TestStreamFoldedLiteralAtVectorBoundaries(t *testing.T) {
	p, _ := CompileLiteral("search", false, false)
	for _, at := range []int{0, 7, 8, 15, 16, 23, 24, 31, 32, 63, 64, blockSize - 1, blockSize + 1} {
		source := strings.Repeat("x", at) + "SeArCh" + "SXXXXH" + strings.Repeat("x", 70)
		var got []int
		err := p.Scan(t.Context(), strings.NewReader(source), ScanOptions{}, func(m Match) bool {
			got = append(got, m.Start)
			return true
		})
		if err != nil || !reflect.DeepEqual(got, []int{at}) {
			t.Fatalf("offset %d: hits %v, error %v", at, got, err)
		}
	}
}

func TestASCIITextRejectsNULAndHighBytes(t *testing.T) {
	data := []byte(strings.Repeat("x", 131))
	for _, at := range []int{0, 7, 8, 15, 16, 31, 32, 63, 64, 127, 128, 130} {
		for _, bad := range []byte{0, 0x80, 0xff} {
			data[at] = bad
			if isASCIIText(data) {
				t.Fatalf("accepted byte %x at %d", bad, at)
			}
		}
		data[at] = 0x7f
	}
	if !isASCIIText(data) {
		t.Fatal("rejected ASCII text")
	}
}

func TestStreamCancellationAndBinary(t *testing.T) {
	literal, _ := CompileLiteral("needle", false, false)
	ctx, stop := context.WithCancel(t.Context())
	stop()
	visit := func(Match) bool {
		t.Fatal("unexpected hit")
		return false
	}
	if err := literal.Scan(ctx, strings.NewReader("needle"), ScanOptions{}, visit); !errors.Is(err, context.Canceled) {
		t.Fatalf("canceled scan: %v", err)
	}
	if err := literal.Scan(t.Context(), strings.NewReader("needle\x00"), ScanOptions{}, visit); !errors.Is(err, ErrBinary) {
		t.Fatalf("binary scan: %v", err)
	}
}
