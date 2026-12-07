package main

import (
	"context"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/highlight"
	"lidelle/internal/lsp"
	"lidelle/internal/symbols"
)

// symbolCache keeps the symbols of a version of a document, which go to
// symbol and the box of a file's name both list.
type symbolCache struct {
	doc     int
	version uint64
	// markdown is whether the symbols are the headings of a Markdown text,
	// which the language of the document may change without its text.
	markdown bool
	symbols  []symbols.Symbol
	names    []string
}

// markdownOf reports whether a document reads as Markdown, whose symbols
// are its headings rather than its declarations.
func markdownOf(d *editor) bool {
	return d != nil && d.hl != nil && strings.EqualFold(highlight.Name(d.hl.Lexer()), "markdown")
}

// symbolsOf returns the symbols of a document, and their names as the
// queries of the lists that show them match: the one place go to symbol
// and the box of a file's name read them from.
func (a *app) symbolsOf(d *editor) ([]symbols.Symbol, []string) {
	if d == nil || d.paged != nil {
		return nil, nil
	}
	if lang := offlineLanguage(d.document); lang != "" {
		snap := d.buf.Snapshot()
		if d.unread() || snap.ByteLen() > offlineSyntaxLimit {
			return nil, nil
		}
		j := a.requestOfflineSyntax(d.document, snap, lang)
		<-j.done
		if j.result != nil {
			return j.result.symbols, j.result.names
		}
		return nil, nil
	}
	sc := &a.quick.syms
	version, markdown := d.buf.Version(), markdownOf(d)
	if sc.doc != d.id || sc.version != version || sc.markdown != markdown || sc.symbols == nil {
		found := symbols.Find(d.buf.Snapshot(), markdown)
		if found == nil {
			found = []symbols.Symbol{}
		}
		names := make([]string, len(found))
		for i, s := range found {
			names[i] = s.Name
		}
		sc.doc, sc.version, sc.markdown = d.id, version, markdown
		sc.symbols, sc.names = found, names
	}
	return sc.symbols, sc.names
}

// documentSymbols returns the symbols of the document shown.
func (a *app) documentSymbols() ([]symbols.Symbol, []string) {
	return a.symbolsOf(a.activeEditor())
}

func (a *app) documentSymbolClient(d *editor) *lsp.Client {
	client := a.lspRunningFor(d.document).live()
	if client != nil && client.SupportsDocumentSymbols() {
		return client
	}
	return nil
}

func (a *app) stepDeclaration(forward bool) {
	d := a.activeEditor()
	if d == nil || d.unread() || d.paged != nil || d.preview != nil {
		return
	}
	snap, sel := d.buf.Snapshot(), d.sel
	use := func(syms []symbols.Symbol) {
		if a.activeEditor() != d || d.buf.Version() != snap.Version() || sel != d.sel {
			return
		}
		if len(syms) == 0 {
			syms, _ = a.symbolsOf(d)
		}
		caret, nearest := sel[1], -1
		for _, sym := range syms {
			if sym.Kind != "function" && sym.Kind != "method" {
				continue
			}
			start, end := snap.LineRange(sym.Line)
			at := min(start+sym.Col, end)
			if forward && at > caret && (nearest < 0 || at < nearest) || !forward && at < caret && at > nearest {
				nearest = at
			}
		}
		if nearest >= 0 {
			a.jumpWithinFile(d, nearest)
		}
	}
	if s := a.inspector; s != nil && s.ready && s.page == inspectorOutline &&
		s.key.tab == a.activeTab() && s.key.version == snap.Version() {
		use(s.data.symbols)
		return
	}
	client := a.documentSymbolClient(d)
	if client == nil {
		use(nil)
		return
	}
	uri := serverURI(d.path)
	bg.Go(func() {
		defer recoverCrash()
		ctx, cancel := context.WithTimeout(context.Background(), 1600*time.Millisecond)
		defer cancel()
		got, _ := client.DocumentSymbols(ctx, uri)
		syms := projectDocumentSymbols(snap, uri, got, nil, 0)
		a.post(func() { use(syms) })
	})
}

func (a *app) stepProblem(forward bool) {
	d := a.activeEditor()
	if d == nil || d.unread() || d.paged != nil || d.preview != nil {
		return
	}
	snap, caret := d.buf.Snapshot(), d.sel[1]
	nearest, wrap := -1, -1
	for diagnostic := range d.diagnostics() {
		at := posRune(snap, diagnostic.Range.Start)
		if forward {
			if wrap < 0 || at < wrap {
				wrap = at
			}
			if at > caret && (nearest < 0 || at < nearest) {
				nearest = at
			}
		} else {
			wrap = max(wrap, at)
			if at < caret {
				nearest = max(nearest, at)
			}
		}
	}
	if nearest < 0 {
		nearest = wrap
	}
	if nearest >= 0 && nearest != caret {
		a.jumpWithinFile(d, nearest)
	}
}

func (a *app) jumpWithinFile(d *editor, at int) {
	if here := a.navHere(); here != nil {
		a.navPush(here)
	}
	d.collapse()
	d.selectRange(at, at, true)
	d.lightLanding()
	a.focusColumn()
	a.invalidate()
}

// goToSymbol queues an edit of an editor that goes to a symbol: the line it
// is on to the top of the view, with its name selected. The carets besides
// the first go, as a jump of the app's takes them away.
func (a *app) goToSymbol(d *editor, sym symbols.Symbol) {
	if d == nil {
		return
	}
	a.queueEdit(d, func(d *editor) {
		d.collapse()
		a.jumpToScope(d, sym.Line)
		s, _ := d.buf.Snapshot().LineRange(sym.Line)
		end := sym.EndCol
		if end <= sym.Col {
			end = sym.Col + utf8.RuneCountInString(sym.Name)
		}
		d.selectRange(s+sym.Col, s+end, false)
	})
}

// symbolIcon is the mark of a kind of symbol, and its color.
func (a *app) symbolIcon(kind string) (*ui.SVG, style.Color) {
	p := a.pal
	switch kind {
	case "function", "method":
		return iconFunction(), p.syntax[highlight.Function]
	case "class":
		return iconBox(), p.syntax[highlight.Type]
	case "interface":
		return iconBraces(), p.syntax[highlight.Type]
	case "type", "enum":
		return iconType(), p.syntax[highlight.Type]
	case "heading":
		return iconHash(), p.syntax[highlight.Heading]
	}
	return iconHash(), p.muted
}
