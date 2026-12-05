package text_test

import (
	"testing"

	"lidelle/internal/kernel/text"
)

func TestLineEndingsRoundTrip(t *testing.T) {
	tests := []struct {
		raw, normalized string
		ending          text.LineEnding
		bom             bool
	}{
		{"", "", text.LF, false},
		{"\ufeff", "", text.LF, true},
		{"a\nb\n", "a\nb\n", text.LF, false},
		{"a\r\nb\r\n", "a\nb\n", text.CRLF, false},
		{"a\rb\r", "a\nb\n", text.CR, false},
		{"\ufeff中\r\n🙂\ra\nb", "中\n🙂\na\nb", text.Mixed, true},
	}
	for _, tc := range tests {
		got, meta := text.NormalizeLineEndings([]byte(tc.raw))
		if got != tc.normalized || meta.LineEnding != tc.ending || meta.BOM != tc.bom {
			t.Errorf("normalize %q = %q, %+v", tc.raw, got, meta)
		}
		if restored := string(text.RestoreLineEndings(got, meta)); restored != tc.raw {
			t.Errorf("restore = %q, want %q", restored, tc.raw)
		}
	}
}

func TestSnapshotCoordinates(t *testing.T) {
	source := "中🙂e\u0301\n\n字\n"
	s := text.NewSnapshot(text.Ref{Doc: "doc", Revision: 2}, text.Go, "file:///source.go", source)
	tests := []struct {
		byteOffset, line, utf8Column, utf16Column int
	}{
		{0, 0, 0, 0}, {3, 0, 3, 1}, {7, 0, 7, 3}, {8, 0, 8, 4}, {10, 0, 10, 5},
		{11, 1, 0, 0}, {12, 2, 0, 0}, {15, 2, 3, 1}, {16, 3, 0, 0},
	}
	for _, tc := range tests {
		for encoding, column := range map[text.Encoding]int{text.UTF8: tc.utf8Column, text.UTF16: tc.utf16Column} {
			p := text.Position{Line: tc.line, Column: column}
			if offset, err := s.Offset(p, encoding); err != nil || offset != tc.byteOffset {
				t.Errorf("Offset(%+v, %v) = %d, %v; want %d", p, encoding, offset, err, tc.byteOffset)
			}
			if got, err := s.Position(tc.byteOffset, encoding); err != nil || got != p {
				t.Errorf("Position(%d, %v) = %+v, %v; want %+v", tc.byteOffset, encoding, got, err, p)
			}
		}
	}
	for _, offset := range []int{-1, 1, 2, 4, 5, 6, 9, 13, 17} {
		if _, err := s.Position(offset, text.UTF8); err == nil {
			t.Errorf("invalid byte offset %d accepted", offset)
		}
	}
	for encoding, invalid := range map[text.Encoding][]int{text.UTF8: {1, 4, 9, 11}, text.UTF16: {2, 6, -1}} {
		for _, column := range invalid {
			if _, err := s.Offset(text.Position{Column: column}, encoding); err == nil {
				t.Errorf("invalid column %d in %v accepted", column, encoding)
			}
		}
	}
	if got, ok := s.LineText(0); !ok || got != "中🙂e\u0301" {
		t.Errorf("line zero = %q, %t", got, ok)
	}
	if got, ok := s.LineSpan(2); !ok || got != (text.Span{Start: 12, End: 15}) {
		t.Errorf("line two span = %+v, %t", got, ok)
	}
	if s.LineCount() != 4 {
		t.Errorf("LineCount = %d", s.LineCount())
	}
	var empty text.Snapshot
	if p, err := empty.Position(0, text.UTF16); empty.LineCount() != 1 || err != nil || p != (text.Position{}) {
		t.Errorf("empty snapshot: count %d, position %+v, %v", empty.LineCount(), p, err)
	}
}

func TestDetectLanguage(t *testing.T) {
	tests := []struct {
		name, head string
		want       text.LanguageID
	}{
		{"Build/Makefile", "", text.Makefile}, {"Dockerfile.dev", "", text.Dockerfile},
		{"CMakeLists.txt", "", text.CMake}, {".zshrc", "", text.Shell},
		{"App.TSX", "", text.TSX}, {"App.jsx", "", text.JSX}, {"drawing.svg", "", text.SVG},
		{"notes.tex", "", text.TeX}, {"pic.tiff", "", text.Image}, {"table.tsv", "", text.TSV},
		{"script", "\ufeff#!/usr/bin/env -S python3.12 -u\r\n", text.Python},
		{"script.unknown", "#!/usr/bin/env -u VAR TEST=1 bash\n", text.Shell},
		{"", "%PDF-1.7", text.PDF}, {"README", "notes", text.Plaintext},
	}
	for _, tc := range tests {
		if got := text.DetectLanguage(tc.name, []byte(tc.head)); got != tc.want {
			t.Errorf("detect %q = %q, want %q", tc.name, got, tc.want)
		}
	}
}
