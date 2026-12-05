package main

import (
	"cmp"
	"context"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/fold"
	"lidelle/internal/kernel/syntax"
	"lidelle/internal/kernel/text"
	"lidelle/internal/symbols"
)

const offlineSyntaxLimit = 512 << 10

type offlineSyntaxCache struct {
	job *offlineSyntaxJob
}

type offlineSyntaxJob struct {
	version uint64
	path    string
	lang    text.LanguageID
	cancel  context.CancelFunc
	done    chan struct{}
	result  *offlineSyntaxResult // immutable after done closes
}

type offlineSyntaxResult struct {
	symbols     []symbols.Symbol
	names       []string
	folds       []fold.Range
	diagnostics []diagnostic
	errors      int
}

func offlineLanguage(d *document) text.LanguageID {
	switch languageOf(d) {
	case "go":
		return text.Go
	case "json":
		return text.JSON
	}
	return ""
}

func (d *document) offlineResult() *offlineSyntaxResult {
	j := d.offlineSyntax.job
	if j == nil || d.buf.Version() != j.version || d.path != j.path || offlineLanguage(d) != j.lang {
		return nil
	}
	select {
	case <-j.done:
		return j.result
	default:
		return nil
	}
}

func (d *document) offlineDiagnostics() []diagnostic {
	if r := d.offlineResult(); r != nil {
		return r.diagnostics
	}
	return nil
}

func (d *document) cancelOfflineSyntax() {
	if j := d.offlineSyntax.job; j != nil {
		j.cancel()
		d.offlineSyntax.job = nil
	}
}

// requestOfflineSyntax shares one task between every view and consumer of
// the current revision. Exact navigation can wait for a result already in
// flight. Drawing only schedules it and reads the previous fold projection.
func (a *app) requestOfflineSyntax(d *document, snap ui.TextSnapshot, lang text.LanguageID) *offlineSyntaxJob {
	prev := d.offlineSyntax.job
	if prev != nil && prev.version == snap.Version() && prev.lang == lang && prev.path == d.path {
		return prev
	}
	if prev != nil {
		prev.cancel()
	}
	ctx, cancel := context.WithCancel(context.Background())
	j := &offlineSyntaxJob{version: snap.Version(), path: d.path, lang: lang, cancel: cancel, done: make(chan struct{})}
	d.offlineSyntax.job = j
	ref := text.Ref{Doc: text.DocID(strconv.Itoa(d.id)), Revision: j.version}
	bg.Go(func() {
		defer recoverCrash()
		func() {
			defer close(j.done)
			if prev != nil {
				<-prev.done
			}
			if ctx.Err() == nil {
				j.result = analyzeOffline(ctx, ref, lang, j.path, snap)
			}
		}()
		if ctx.Err() != nil {
			return
		}
		a.post(func() {
			if d.offlineSyntax.job == j && d.offlineResult() != nil {
				a.useOfflineFolds(d, j.result.folds)
			}
		})
	})
	return j
}

func analyzeOffline(ctx context.Context, ref text.Ref, lang text.LanguageID, path string, snap ui.TextSnapshot) *offlineSyntaxResult {
	s := text.NewSnapshot(ref, lang, path, snap.String())
	analysis, err := syntax.Analyze(ctx, s)
	if err != nil {
		return nil
	}
	out := &offlineSyntaxResult{}
	var addSymbols func([]syntax.Symbol, int)
	addSymbols = func(syms []syntax.Symbol, depth int) {
		for _, sym := range syms {
			// A Go package clause names the file's namespace rather than a
			// declaration to navigate to in this file.
			if sym.Kind == syntax.SymbolPackage {
				continue
			}
			start, end := sym.SelectionSpan.Start, sym.SelectionSpan.End
			if end > start && s.Text()[start] == '"' {
				start++
				if end > start && s.Text()[end-1] == '"' {
					end--
				}
			}
			p, err := s.Position(start, text.UTF8)
			if err == nil {
				line, _ := s.LineText(p.Line)
				col := utf8.RuneCountInString(line[:p.Column])
				endCol := col + utf8.RuneCountInString(s.Text()[start:end])
				kind := string(sym.Kind)
				if sym.Kind == syntax.SymbolStruct {
					kind = "class"
				}
				// The projection must not retain the source for a short suffix.
				out.symbols = append(out.symbols, symbols.Symbol{
					Line: p.Line, Col: col, EndCol: endCol, Name: strings.Clone(truncate(sym.Name, 300)),
					Detail: strings.Clone(truncate(sym.Detail, 100)), Kind: kind, Depth: depth,
				})
			}
			addSymbols(sym.Children, depth+1)
		}
	}
	addSymbols(analysis.Symbols, 0)
	if lang == text.Go && len(analysis.Symbols) == 0 {
		// A partial file without a package can still contain declarations.
		out.symbols = symbols.Find(snap, false)
	}
	slices.SortStableFunc(out.symbols, func(a, b symbols.Symbol) int {
		return cmp.Or(cmp.Compare(a.Line, b.Line), cmp.Compare(a.Col, b.Col))
	})
	for _, sym := range out.symbols {
		out.names = append(out.names, sym.Name)
	}
	var folds []fold.Range
	for _, r := range analysis.Folds {
		end := r.EndLine
		if r.Kind != syntax.FoldComment {
			end-- // Lidelle leaves a closing delimiter visible.
		}
		if end > r.StartLine {
			folds = append(folds, fold.Range{Start: r.StartLine, End: end})
		}
	}
	if lang == text.Go {
		for _, b := range analysis.Brackets {
			if s.Text()[b.Open.Start] == '{' {
				continue // already represented by FoldBlock
			}
			first, err := s.Position(b.Open.Start, text.UTF8)
			last, endErr := s.Position(b.Close.Start, text.UTF8)
			if err == nil && endErr == nil && last.Line > first.Line+1 {
				folds = append(folds, fold.Range{Start: first.Line, End: last.Line - 1})
			}
		}
	}
	out.folds = fold.Normalize(folds)
	for _, dg := range analysis.Diagnostics {
		start, err := s.Position(dg.Span.Start, text.UTF16)
		end, endErr := s.Position(dg.Span.End, text.UTF16)
		if err == nil && endErr == nil {
			out.diagnostics = append(out.diagnostics, diagnostic{
				Range:   textRange{Start: position{Line: start.Line, Character: start.Column}, End: position{Line: end.Line, Character: end.Column}},
				Message: dg.Message, Code: dg.Code, Severity: string(dg.Severity), source: dg.Source,
			})
			out.errors++
		}
	}
	return out
}

func (a *app) useOfflineFolds(d *document, ranges []fold.Range) {
	s, version, lang := &d.foldScan, d.buf.Version(), foldLang(d)
	if s.done && s.version == version && s.lang == lang {
		return
	}
	s.version, s.lang, s.ranges, s.done = version, lang, ranges, true
	a.foldsFound(d)
}

func (a *app) offlineFolds(d *document, snap ui.TextSnapshot, lang text.LanguageID, now bool) []fold.Range {
	if d.unread() || snap.ByteLen() > offlineSyntaxLimit {
		d.cancelOfflineSyntax()
		return nil
	}
	s := &d.foldScan
	if !now && s.done && s.version != snap.Version() {
		if s.seen != snap.Version() {
			s.seen, s.seenAt = snap.Version(), time.Now()
		}
		if wait := foldScanDelay - time.Since(s.seenAt); wait > 0 {
			if s.timer == nil {
				a.foldTimer(d, wait)
			}
			return s.ranges
		}
	}
	j := a.requestOfflineSyntax(d, snap, lang)
	if now {
		<-j.done
	}
	if r := d.offlineResult(); r != nil {
		a.useOfflineFolds(d, r.folds)
	}
	return s.ranges
}
