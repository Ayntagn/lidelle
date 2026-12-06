package main

import (
	"context"
	"errors"
	"io"
	"os"
	"regexp"
	"strings"
	"syscall"
	"unicode/utf8"

	"lidelle/internal/kernel/text"
	"lidelle/internal/pagedtext"
	"lidelle/internal/remote"
	"lidelle/internal/search"
)

type searchSources struct {
	texts map[string]string
	pages map[string]*pagedtext.Paged
}

func newSearchSources() searchSources {
	return searchSources{make(map[string]string), make(map[string]*pagedtext.Paged)}
}

func (s searchSources) add(rel string, d *document) {
	if d.paged != nil {
		s.pages[rel] = d.paged
	} else {
		s.texts[rel] = d.buf.String()
	}
}

func searchRevision(d *document) uint64 {
	if d.paged != nil {
		return d.paged.Version()
	}
	return d.buf.Version()
}

func streamSearchFile(ctx context.Context, root, rel string, sources searchSources, literal search.Literal, limit int, partial bool) *searchFile {
	f := &searchFile{path: remote.Join(root, rel), rel: rel}
	if err := scanSearchFile(ctx, f, sources, literal, limit); err != nil {
		f.matches = nil
	}
	if len(f.matches) == 0 && !partial {
		return nil
	}
	return f
}

func scanSearchFile(ctx context.Context, f *searchFile, sources searchSources, literal search.Literal, limit int) error {
	visit := func(m search.Match) bool {
		hitEnd := min(len(m.Hit), previewBytes)
		for hitEnd < len(m.Hit) && !utf8.RuneStart(m.Hit[hitEnd]) {
			hitEnd--
		}
		match := searchMatch{
			start: m.Start, end: m.End, line: m.Line, col: m.Column,
			pre: string(m.Before), hit: string(m.Hit[:hitEnd]), post: string(m.After),
		}
		match.captureText(m.Text)
		f.matches = append(f.matches, match)
		return len(f.matches) < limit
	}
	var reader io.Reader
	opts := search.ScanOptions{Preview: true}
	if paged := sources.pages[f.rel]; paged != nil {
		r, _, err := paged.OpenReader(ctx)
		if err != nil {
			return err
		}
		defer r.Close()
		reader, opts.NormalizeCR = r, true
	} else if edited, ok := sources.texts[f.rel]; ok {
		reader = strings.NewReader(edited)
	} else {
		// Opening with O_NONBLOCK also handles FIFO symlink targets safely.
		r, err := os.OpenFile(f.path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
		if err != nil {
			return err
		}
		defer r.Close()
		info, err := r.Stat()
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() || info.Size() > maxStreamSearchBytes {
			return errors.New("file is outside the search size budget")
		}
		opts.StripBOM, opts.NormalizeCRLF = true, true
		opts.NormalizeCR = info.Size() >= pagedtext.Threshold
		return literal.ScanFile(ctx, r, info.Size(), opts, visit)
	}
	return literal.Scan(ctx, reader, opts, visit)
}

type pagedReplacement struct {
	model   *pagedtext.Paged
	id      int
	path    string
	version uint64
	edits   []pagedtext.Edit
}

func collectPagedReplacements(model *pagedtext.Paged, literal search.Literal, with string, only *searchMatch) ([]pagedtext.Edit, uint64, error) {
	ctx := context.Background()
	reader, version, err := model.OpenReader(ctx)
	if err != nil {
		return nil, 0, err
	}
	defer reader.Close()
	var edits []pagedtext.Edit
	err = literal.Scan(ctx, reader, search.ScanOptions{NormalizeCR: true}, func(m search.Match) bool {
		if only != nil {
			if m.Start > only.start {
				return false
			}
			if m.Start != only.start || !only.sameText(m.Text) {
				return true
			}
		}
		edits = append(edits, pagedtext.Edit{Span: text.Span{Start: m.Start, End: m.End}, Text: with})
		return only == nil && len(edits) <= maxSearchMatches
	})
	if err != nil {
		return nil, 0, err
	}
	if len(edits) > maxSearchMatches {
		return nil, 0, errors.New("too many matches to replace in one pass")
	}
	return edits, version, nil
}

func (a *app) applyPagedReplacement(job pagedReplacement) (int, error) {
	if len(job.edits) == 0 {
		return 0, nil
	}
	index := a.docIndex(job.path)
	if index < 0 {
		return 0, pagedtext.ErrStale
	}
	d := a.docs[index]
	if d.id != job.id || d.paged != job.model {
		return 0, pagedtext.ErrStale
	}
	ed := d.main()
	if ed == nil || ed.locked() {
		return 0, pagedtext.ErrStale
	}
	if err := ed.flushPagedEdit(); err != nil {
		return 0, err
	}
	if job.model.Version() != job.version {
		return 0, pagedtext.ErrStale
	}
	changed, err := ed.applyPagedEdits(job.edits)
	if !changed || err != nil {
		return 0, err
	}
	return len(job.edits), nil
}

func replaceSearchFile(path string, re *regexp.Regexp, tmpl string, literal search.Literal, stream bool, with string, only *searchMatch) (int, error) {
	if !stream || remote.Is(path) {
		return replaceInFile(path, re, tmpl, only)
	}
	info, err := os.Stat(path)
	if err != nil {
		return 0, err
	}
	if !info.Mode().IsRegular() || info.Size() > maxStreamSearchBytes {
		return 0, errors.New("file is outside the search size budget")
	}
	if info.Size() < pagedtext.Threshold {
		return replaceInFile(path, re, tmpl, only)
	}
	ctx := context.Background()
	p, _, err := pagedtext.Open(ctx, path)
	if err != nil {
		return 0, err
	}
	defer p.Close()
	edits, _, err := collectPagedReplacements(p, literal, with, only)
	if err != nil || len(edits) == 0 {
		return 0, err
	}
	if changed, err := p.Apply(edits); err != nil || !changed {
		return 0, err
	}
	if _, err := p.Save(ctx, path, false); err != nil {
		return 0, err
	}
	return len(edits), nil
}
