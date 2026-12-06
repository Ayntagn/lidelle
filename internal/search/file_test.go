package search

import (
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestScanFilePreservesMatchesAtBlockBoundaries(t *testing.T) {
	for _, variant := range []string{"ascii", "mixed"} {
		t.Run(variant, func(t *testing.T) {
			data := bytes.Repeat([]byte("2026 INFO regular event\n"), 256*1024)
			copy(data[fileScanBlock-5:], " TRACKmark ")
			copy(data[3*fileScanBlock-3:], " trackMARK ")
			if variant == "mixed" {
				copy(data[4*fileScanBlock+8192:], " \r\ntrackmarK ")
			}
			path := filepath.Join(t.TempDir(), "events.log")
			if err := os.WriteFile(path, data, 0o600); err != nil {
				t.Fatal(err)
			}
			f, err := os.Open(path)
			if err != nil {
				t.Fatal(err)
			}
			defer f.Close()

			literal, ok := CompileLiteral("trackmark", false, true)
			if !ok {
				t.Fatal("could not compile literal")
			}
			opts := ScanOptions{Preview: true, NormalizeCR: true, StripBOM: true}
			var want, got []Match
			appendMatch := func(out *[]Match) func(Match) bool {
				return func(m Match) bool {
					m.Before, m.Text = bytes.Clone(m.Before), bytes.Clone(m.Text)
					m.Hit, m.After = bytes.Clone(m.Hit), bytes.Clone(m.After)
					*out = append(*out, m)
					return true
				}
			}
			if err := literal.Scan(t.Context(), bytes.NewReader(data), opts, appendMatch(&want)); err != nil {
				t.Fatal(err)
			}
			if err := literal.ScanFile(t.Context(), f, int64(len(data)), opts, appendMatch(&got)); err != nil {
				t.Fatal(err)
			}
			if len(want) < 2 || !reflect.DeepEqual(got, want) {
				t.Fatalf("file matches: %+v, want %+v", got, want)
			}
		})
	}
}
