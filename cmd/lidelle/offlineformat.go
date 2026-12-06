package main

import (
	"bytes"
	"encoding/json"
	"go/format"
	"strings"
	"time"
	"unicode/utf8"

	"lidelle/internal/bg"
	"lidelle/internal/kernel/text"
	"lidelle/locales"
)

// formatOffline is the fallback for Go and JSON when no plugin or live
// language server formats them. It publishes one edit of the same revision.
func (a *app) formatOffline(d *editor, limit time.Duration, quiet bool, then func()) bool {
	lang, snap := offlineLanguage(d.document), d.buf.Snapshot()
	if lang == "" || snap.ByteLen() > offlineSyntaxLimit {
		return false
	}
	deadline := time.Now().Add(limit)
	style := d.indent
	indent := style.unit()
	mixedTabs := style.configured && style.tabs && style.cols()%style.tabWidth() != 0
	if mixedTabs {
		indent = strings.Repeat(" ", style.cols())
	}
	if indent == "" {
		indent = "  "
	}
	path := d.path
	bg.Go(func() {
		old := snap.String()
		var err error
		var next string
		switch lang {
		case text.Go:
			var out []byte
			out, err = format.Source([]byte(old))
			next = string(out)
		case text.JSON:
			var out bytes.Buffer
			err = json.Indent(&out, []byte(old), "", indent)
			next = out.String()
			if err == nil && mixedTabs {
				// Indent builds each level by repeating one unit. Convert
				// each full prefix so tabs can align from the start of its line.
				var normalized strings.Builder
				for line := range strings.SplitAfterSeq(next, "\n") {
					rest := strings.TrimLeft(line, " ")
					normalized.WriteString(style.padding(0, len(line)-len(rest)))
					normalized.WriteString(rest)
				}
				next = normalized.String()
			}
		}
		a.post(func() {
			if then != nil {
				defer then()
			}
			if d.buf.Version() != snap.Version() || d.path != path || offlineLanguage(d.document) != lang || len(d.views) == 0 {
				return
			}
			if err != nil || time.Now().After(deadline) {
				if !quiet {
					if err == nil {
						a.fail("%s", locales.LspFormatTimeout())
					} else {
						a.fail("%s", locales.FormatFailed(string(lang), firstLine(err.Error())))
					}
				}
				return
			}
			applyOfflineFormat(d, old, next)
		})
	})
	return true
}

// minifyJSON compacts a bounded full buffer, retaining JSON tokens as
// written and recording the change as one undoable edit.
func (a *app) minifyJSON(d *editor) {
	if d == nil || d.preview != nil || d.locked() || offlineLanguage(d.document) != text.JSON {
		a.wave2aNotice(locales.MinifyJSONUnavailable)
		return
	}
	if d.paged != nil {
		a.wave2aNotice(locales.MinifyJSONTooLarge, offlineSyntaxLimit/1024)
		return
	}
	a.queueEdit(d, func(d *editor) {
		if d.locked() || d.preview != nil || d.paged != nil || offlineLanguage(d.document) != text.JSON {
			return
		}
		snap := d.buf.Snapshot()
		if snap.ByteLen() > offlineSyntaxLimit {
			a.wave2aNotice(locales.MinifyJSONTooLarge, offlineSyntaxLimit/1024)
			return
		}
		old := snap.String()
		var compact bytes.Buffer
		if err := json.Compact(&compact, []byte(old)); err != nil {
			a.wave2aNotice(locales.MinifyJSONInvalid)
			return
		}
		if next := compact.String(); next != old {
			d.endSnippet()
			applyOfflineFormat(d, old, next)
		}
	})
}

func applyOfflineFormat(d *editor, old, next string) {
	if old == next {
		return
	}
	first, oldEnd, newEnd := commonEnds(old, next)
	edit := textEdit{utf8.RuneCountInString(old[:first]), utf8.RuneCountInString(old[:oldEnd]), next[first:newEnd]}
	sel := d.sel
	for i, at := range sel {
		sel[i] = formattedCaret(old, next, edit, at)
	}
	d.edit(sel, edit)
}

// formattedCaret follows text through indentation and spacing changes. The
// unchanged prefix and suffix also cover carets outside reordered Go imports.
func formattedCaret(before, after string, edit textEdit, at int) int {
	n := utf8.RuneCountInString(edit.text)
	if at < edit.start || at >= edit.end {
		return movedBy(at, edit.start, edit.end, n)
	}
	a, b := []rune(before), []rune(after)
	space := func(r rune) bool { return r == ' ' || r == '\t' || r == '\r' || r == '\n' }
	i, j := edit.start, edit.start
	for i < at && j < len(b) {
		switch {
		case a[i] == b[j]:
			i++
			j++
		case space(a[i]):
			i++
		case space(b[j]):
			j++
		default:
			return edit.start + min(at-edit.start, n)
		}
	}
	if !space(a[at]) {
		for j < len(b) && space(b[j]) {
			j++
		}
	}
	return j
}
