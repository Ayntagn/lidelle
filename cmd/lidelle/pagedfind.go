package main

import (
	"context"
	"sort"
	"unicode/utf8"

	"lidelle/internal/bg"
	"lidelle/internal/kernel/text"
	"lidelle/internal/pagedtext"
	"lidelle/internal/search"
	"lidelle/locales"
)

func (f *findState) cancelPagedScan() {
	if f.stopScan != nil {
		f.stopScan()
		f.stopScan = nil
		f.pending, f.pendingDoc = 0, 0
		f.stale = true
	}
}

func (a *app) searchPaged(d *editor) {
	f := &a.find
	key, id, version := f.pattern(), d.id, d.paged.Version()
	if f.paged && !f.stale && f.key == key && f.doc == id &&
		(f.version == version || f.stopScan != nil && f.pending == version) {
		return
	}
	queryChanged := !f.paged || f.key != key || f.doc != id
	f.cancelPagedScan()
	f.key, f.doc, f.paged, f.stale = key, id, true, false
	f.matches, f.err, f.reveal = nil, "", false
	f.cur, f.version, f.re = -1, 0, nil
	if f.query == "" {
		f.version = version
		return
	}
	if f.regex {
		f.version, f.err = version, locales.FindFullBuffer()
		return
	}
	literal, ok := search.CompileLiteral(f.query, f.matchCase, f.word)
	if !ok {
		f.version, f.err = version, locales.FindInvalid()
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	f.stopScan, f.pending, f.pendingDoc = cancel, version, id
	model := d.paged
	bg.Go(func() {
		defer recoverCrash()
		reader, captured, err := model.OpenReader(ctx)
		var matches [][2]int
		if err == nil {
			err = literal.Scan(ctx, reader, search.ScanOptions{NormalizeCR: true}, func(m search.Match) bool {
				matches = append(matches, [2]int{m.Start, m.End})
				return len(matches) < maxMatches
			})
			reader.Close()
		}
		if ctx.Err() != nil {
			return
		}
		a.post(func() {
			if ctx.Err() != nil || !f.open || !f.paged || f.key != key || f.doc != id {
				return
			}
			f.stopScan, f.pending, f.pendingDoc = nil, 0, 0
			cancel()
			if err != nil {
				f.version, f.err = version, err.Error()
				return
			}
			edit := a.textEditor()
			if captured != version || model.Version() != version || edit == nil || edit.id != id || edit.paged != model {
				f.stale = true
				return
			}
			f.matches, f.version = matches, version
			if len(matches) != 0 {
				base, _ := edit.pagedVisibleNormalizedRange()
				view := edit.pagedView()
				caret := int(base) + byteAtRune(view.window.Text, min(edit.sel[0], edit.sel[1]))
				f.cur = sort.Search(len(matches), func(i int) bool { return matches[i][1] > caret }) % len(matches)
				f.reveal = queryChanged
			}
		})
	})
}

func (d *editor) selectNormalizedMatch(start, end int) error {
	if err := d.flushPagedEdit(); err != nil {
		return err
	}
	ctx := context.Background()
	from, err := d.paged.PhysicalOffset(ctx, int64(start))
	if err != nil {
		return err
	}
	to, err := d.paged.PhysicalOffset(ctx, int64(end))
	if err != nil {
		return err
	}
	return d.placePagedSelection([2]int64{from, to})
}

func (a *app) replacePaged(d *editor, by int, all bool) {
	if d.locked() || d.flushPagedEdit() != nil {
		return
	}
	a.searchPaged(d)
	f := &a.find
	if f.cur < 0 || f.cur >= len(f.matches) || f.version != d.paged.Version() {
		return
	}
	matches := f.matches
	if !all {
		matches = matches[f.cur : f.cur+1]
	}
	edits := make([]pagedtext.Edit, 0, len(matches))
	for _, span := range matches {
		edits = append(edits, pagedtext.Edit{Span: text.Span{Start: span[0], End: span[1]}, Text: f.with})
	}
	if changed, err := d.applyPagedEdits(edits); err != nil {
		a.fail("%s", err.Error())
	} else if changed && all {
		a.fail("%s", locales.FindReplaced(len(edits)))
	} else if !all && by < 0 {
		// The next scan chooses its current result relative to the caret.
		f.stale = true
	}
}

type pagedFindMatch struct {
	from, to int
	cur      bool
}

func (a *app) pagedFindMatches(d *editor) []pagedFindMatch {
	f := &a.find
	if !f.open || !f.paged || f.doc != d.id || f.version != d.paged.Version() || len(f.matches) == 0 {
		return nil
	}
	start, end := d.pagedVisibleNormalizedRange()
	if start == end {
		return nil
	}
	first := sort.Search(len(f.matches), func(i int) bool { return int64(f.matches[i][1]) > start })
	var result []pagedFindMatch
	window := d.pagedView().window.Text
	offset, runes := 0, 0
	for i := first; i < len(f.matches) && int64(f.matches[i][0]) < end && len(result) < 500; i++ {
		match := f.matches[i]
		from := max(int(start), match[0]) - int(start)
		to := min(int(end), match[1]) - int(start)
		runes += utf8.RuneCountInString(window[offset:from])
		begin := runes
		runes += utf8.RuneCountInString(window[from:to])
		result = append(result, pagedFindMatch{begin, runes, i == f.cur})
		offset = to
	}
	return result
}
