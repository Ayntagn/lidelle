package main

import (
	"strings"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

func TestMinifyJSONPreservesTokensAndUndo(t *testing.T) {
	const before = " \n { \"letter\" : \" é😀 \\n \",\n \"number\" : 9007199254740993, \"zeros\" : 1.000 }\n"
	const compact = `{"letter":" é😀 \n ","number":9007199254740993,"zeros":1.000}`
	hs, d := editHarness(t, "sample.json", before)
	hs.a.run(cmdMinifyJSON)
	hs.settle()
	expectText(t, d, compact)
	// Compacting an already-compact buffer must add no history entry.
	hs.a.run(cmdMinifyJSON)
	hs.settle()
	hs.key(ui.Cmd, ui.KeyZ)
	expectText(t, d, before)
}

func TestMinifyJSONRefusesInvalidOrLargeDocuments(t *testing.T) {
	for _, tc := range []struct {
		name, source, message string
	}{
		{"invalid", `{"bad": /* comment */ 1}`, locales.Wave2A(locales.MinifyJSONInvalid)},
		{"large", strings.Repeat(strings.Repeat(" ", 1023)+"\n", offlineSyntaxLimit/1024) + "{}", locales.Wave2A(locales.MinifyJSONTooLarge, offlineSyntaxLimit/1024)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			hs, d := editHarness(t, "sample.json", "{}")
			d.edit([2]int{}, textEdit{0, 2, tc.source})
			hs.settle()
			before := d.buf.Version()
			hs.a.run(cmdMinifyJSON)
			hs.settle()
			if d.buf.Version() != before || d.buf.String() != tc.source || !hs.tt.HasText(tc.message) {
				t.Errorf("minify changed the buffer or did not show %q", tc.message)
			}
		})
	}
}
