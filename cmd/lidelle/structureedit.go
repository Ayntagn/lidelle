package main

import (
	"context"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"golang.org/x/text/cases"
	"golang.org/x/text/language"

	"lidelle/internal/kernel/syntax"
	"lidelle/internal/kernel/text"
	"lidelle/locales"
)

func transformCase(change func(string) string) func(*editor) {
	return func(d *editor) {
		snap := d.buf.Snapshot()
		start, end := min(d.sel[0], d.sel[1]), max(d.sel[0], d.sel[1])
		if start == end {
			start, end = wordAtCaret(snap, start)
		}
		before := snap.Slice(start, end)
		if after := change(before); before != after {
			last := start + utf8.RuneCountInString(after)
			selection := [2]int{start, last}
			if d.sel[0] > d.sel[1] {
				selection = [2]int{last, start}
			}
			d.edit(selection, textEdit{start, end, after})
		}
	}
}

func titleCase(s string) string { return cases.Title(language.Und).String(s) }

func uniqueLines(d *editor) {
	snap := d.buf.Snapshot()
	first, last := 0, snap.LineCount()-1
	if d.sel[0] != d.sel[1] {
		first, last = lineSpan(snap, d.sel)
	}
	if last == snap.LineCount()-1 && snap.Line(last) == "" {
		last-- // preserve the final newline
	}
	if last <= first {
		return
	}
	start, _ := snap.LineRange(first)
	_, end := snap.LineRange(last)
	lines := strings.Split(snap.Slice(start, end), "\n")
	seen := make(map[string]bool, len(lines))
	unique := slices.DeleteFunc(lines, func(line string) bool {
		had := seen[line]
		seen[line] = true
		return had
	})
	if len(unique) != len(lines) {
		after := strings.Join(unique, "\n")
		d.edit([2]int{start, start + utf8.RuneCountInString(after)}, textEdit{start, end, after})
	}
}

type structureSelection struct {
	version uint64
	lang    text.LanguageID
	ranges  [][2]int
	at      int
}

func (d *editor) structureLanguage() text.LanguageID {
	if markdownOf(d) {
		return text.Markdown
	}
	lang := text.LanguageID(languageOf(d.document))
	if lang == "" || lang == text.Plaintext {
		return "text" // use the generic tokenizer for brackets in plain text
	}
	return lang
}

func expandSyntaxSelection(d *editor) {
	snap, lang := d.buf.Snapshot(), d.structureLanguage()
	if s := d.structure; s == nil || s.version != snap.Version() || s.lang != lang || s.ranges[s.at] != d.sel {
		selection := [2]int{min(d.sel[0], d.sel[1]), max(d.sel[0], d.sel[1])}
		s := &structureSelection{version: snap.Version(), lang: lang, ranges: [][2]int{d.sel}}
		add := func(r [2]int) {
			if r != selection && r[0] <= selection[0] && r[1] >= selection[1] {
				s.ranges = append(s.ranges, r)
				selection = r
			}
		}
		if snap.ByteLen() <= offlineSyntaxLimit {
			source := snap.String()
			value := text.NewSnapshot(text.Ref{}, lang, d.path, source)
			parsed, err := syntax.Analyze(context.Background(), value)
			if err == nil {
				first := len(snap.Slice(0, selection[0]))
				last := first + len(snap.Slice(selection[0], selection[1]))
				for _, span := range syntax.EnclosingSpans(parsed, text.Span{Start: first, End: last}) {
					add([2]int{utf8.RuneCountInString(source[:span.Start]), utf8.RuneCountInString(source[:span.End])})
				}
			}
		}
		if selection[0] == selection[1] {
			first, last := wordAtCaret(snap, selection[0])
			add([2]int{first, last})
		}
		first, last := lineSpan(snap, selection)
		start, _ := snap.LineRange(first)
		_, end := snap.LineRange(last)
		add([2]int{start, end})
		add([2]int{0, snap.Len()})
		d.structure = s
	}
	s := d.structure
	if s.at+1 < len(s.ranges) {
		s.at++
		r := s.ranges[s.at]
		d.selectRange(r[0], r[1], false)
	}
}

func shrinkSyntaxSelection(d *editor) {
	s := d.structure
	if s == nil || s.version != d.buf.Version() || s.lang != d.structureLanguage() || s.ranges[s.at] != d.sel || s.at == 0 {
		return
	}
	s.at--
	r := s.ranges[s.at]
	d.selectRange(r[0], r[1], false)
}

func (a *app) askFoldLevel() {
	if a.activeEditor() == nil {
		return
	}
	a.prompt = &prompt{title: locales.CmdEditFoldLevel(), hint: locales.FoldLevelHint(), done: func(value string) string {
		level, err := strconv.Atoi(strings.TrimSpace(value))
		if err != nil || level < 1 {
			return locales.FoldLevelInvalid()
		}
		a.editActive(func(d *editor) { a.foldLevel(d, level) })()
		return ""
	}}
}

func (a *app) foldLevel(d *editor, level int) {
	if a.livePreview(d) {
		return
	}
	snap := d.buf.Snapshot()
	var ends []int
	for _, r := range a.foldRangesNow(d.document) {
		for len(ends) > 0 && r.End > ends[len(ends)-1] {
			ends = ends[:len(ends)-1]
		}
		ends = append(ends, r.End)
		if len(ends) == level {
			d.addFold(snap, r)
		}
	}
	a.caretOutOfFolds(d, snap)
}
