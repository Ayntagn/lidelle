package main

import (
	"bufio"
	"context"
	"io"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/highlight"
	"lidelle/internal/kernel/text"
	"lidelle/internal/lsp"
	"lidelle/internal/symbols"
	"lidelle/internal/vfs"
	"lidelle/locales"
)

type inspectorPage int

const (
	inspectorOutline inspectorPage = iota
	inspectorFileInfo
	inspectorQuickHelp
)

type inspector struct {
	page    inspectorPage
	pane    ui.Element
	focused bool
	query   string
	filter  string
	matches []int
	row     int
	key     inspectorKey
	cancel  context.CancelFunc
	ready   bool
	data    inspectorData
}

type inspectorKey struct {
	tab      *colTab
	path     string
	version  uint64
	language string
	server   *lsp.Client
	stamp    *fileStamp
	text     bool
	paged    bool
}

type inspectorData struct {
	symbols       []symbols.Symbol
	count         inspectorCounts
	disk          int64
	hasDisk       bool
	hasTextCounts bool
}

func (s *inspector) clearRead() {
	if s.cancel != nil {
		s.cancel()
	}
	s.key, s.cancel, s.ready, s.data = inspectorKey{}, nil, false, inspectorData{}
	s.filter, s.matches = "", nil
}

func (a *app) toggleInspector() {
	if s := a.inspector; s != nil {
		s.clearRead()
		a.inspector = nil
		if s.focused {
			a.focusColumn()
		}
	} else {
		s := &inspector{row: -1}
		a.inspector = s
	}
	a.host.menuChanged()
	a.invalidate()
}

func (a *app) inspectorView(state *inspector) {
	c := ui.Current()
	box := ui.Column().Key("inspector").Style(
		style.Width(func() float32 { return min(264, max(160, c.Size().Get().Width/3)) }),
		style.MinHeight(0), style.NoShrink(true), style.BorderWidth(0, 0, 0, 1),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.chrome }),
		style.BorderColor(func() style.Color { a.uiChanges(); return a.pal.border }),
	).Label(locales.Inspector()).Ref(&state.pane)
	ui.Watch(box.FocusWithin, func(focused, _ bool) { state.focused = focused })
	box.Children(func() {
		ui.Row().Style(style.Height(28), style.Padding(0, 4, 0, 10), style.Align(style.Center), style.Gap(4)).Children(func() {
			ui.Text(locales.Inspector()).Style(style.FontSize(12), style.FontWeight(600), style.Grow(1), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }))
			a.iconButton(iconX(), a.withKey(locales.CmdViewInspector(), "view.inspector"), false).OnClick(a.toggleInspector)
		})
		ui.Row().Key("inspector-pages").Style(style.Padding(0, 5, 4, 5), style.Gap(2), style.BorderWidth(0, 0, 1, 0),
			style.BorderColor(func() style.Color { a.uiChanges(); return a.pal.border }),
		).Children(func() {
			for i, label := range []string{locales.InspectorOutline(), locales.InspectorFileInfo(), locales.InspectorQuickHelp()} {
				page := inspectorPage(i)
				active := func() bool { a.uiChanges(); return page == state.page }
				ui.ButtonBase().Key(i).Style(style.Height(24), style.Basis(0), style.MinWidth(0), style.Grow(1), style.Radius(5), style.Align(style.Center), hoverFade,
					style.Dynamic(func() style.Attr { a.uiChanges(); return style.Hover(style.Background(a.pal.hover)) }),
					style.Dynamic(func() style.Attr {
						if active() {
							return style.Background(a.pal.active)
						}
						return style.Of()
					}),
				).Label(label).Selected(active).OnClick(func() {
					if state.page != page {
						state.clearRead()
						state.page = page
						a.changed()
					}
				}).Children(func() {
					ui.Text(label).Style(style.FontSize(11.5), style.SingleLine(true), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.text }))
				})
			}
		})
		ui.DynamicOn(func() inspectorPage { a.uiChanges(); return state.page }, func(page inspectorPage) {
			switch page {
			case inspectorOutline:
				a.inspectorOutlineView(state)
			case inspectorFileInfo:
				ui.Dynamic(func() { a.uiChanges(); a.inspectorInfoView(state) })
			case inspectorQuickHelp:
				ui.Dynamic(func() { a.uiChanges(); a.inspectorHelpView() })
			}
		})
	})
}

// inspect keeps one cancellable read for the active tab and Inspector page.
// The quiet period also lets edits and language-server notifications settle.
func (a *app) inspect(s *inspector, key inspectorKey, load func(context.Context) inspectorData) {
	if s.key == key {
		return
	}
	s.clearRead()
	s.row, s.key = -1, key
	ctx, cancel := context.WithCancel(context.Background())
	s.cancel = cancel
	bg.Go(func() {
		defer recoverCrash()
		delay := time.NewTimer(90 * time.Millisecond)
		defer delay.Stop()
		select {
		case <-ctx.Done():
			return
		case <-delay.C:
		}
		data := load(ctx)
		if ctx.Err() == nil {
			a.post(func() {
				if a.inspector == s && s.key == key && ctx.Err() == nil {
					s.data, s.ready = data, true
				}
			})
		}
	})
}

func (a *app) readInspectorOutline(s *inspector) {
	tab := a.activeTab()
	if tab == nil || tab.ed == nil || tab.ed.unread() || tab.ed.paged != nil {
		s.clearRead()
		return
	}
	d := tab.ed
	snap := d.buf.Snapshot()
	key := inspectorKey{tab: tab, path: d.path, version: snap.Version(), language: languageOf(d.document)}
	markdown := markdownOf(d)
	if !markdown {
		key.server = a.documentSymbolClient(d)
	}
	if s.key != key {
		var offline *offlineSyntaxJob
		if lang := offlineLanguage(d.document); lang != "" && snap.ByteLen() <= offlineSyntaxLimit {
			offline = a.requestOfflineSyntax(d.document, snap, lang)
		}
		a.inspect(s, key, func(ctx context.Context) inspectorData {
			if key.server != nil {
				request, cancel := context.WithTimeout(ctx, 1600*time.Millisecond)
				defer cancel()
				uri := serverURI(key.path)
				if found, err := key.server.DocumentSymbols(request, uri); err == nil {
					if syms := projectDocumentSymbols(snap, uri, found, nil, 0); len(syms) > 0 {
						return inspectorData{symbols: syms}
					}
				}
			}
			switch {
			case ctx.Err() != nil:
				return inspectorData{}
			case offline != nil:
				select {
				case <-ctx.Done():
				case <-offline.done:
					if offline.result != nil {
						return inspectorData{symbols: offline.result.symbols}
					}
				}
			case markdown:
				o := readOutline(snap)
				for i := range o.heads {
					o.heads[i].Name = o.label(i)
					o.heads[i].Depth = 0
					if parent := o.parent[i]; parent >= 0 {
						o.heads[i].Depth = o.heads[parent].Depth + 1
					}
				}
				return inspectorData{symbols: o.heads}
			default:
				return inspectorData{symbols: symbols.Find(snap, false)}
			}
			return inspectorData{}
		})
	}

}

func (a *app) inspectorOutlineView(s *inspector) {
	ui.Watch(a.uiChanges, func(_, _ uint64) { a.readInspectorOutline(s) })
	ui.Show(func() bool { a.uiChanges(); return s.key.tab == nil }, func() {
		a.inspectorNote(locales.InspectorNoSymbols())
	}, func() {
		rows := ui.NewSignalFunc([]symbols.Symbol(nil), nil)
		var prior inspectorKey
		var query string
		var available bool
		refresh := func() {
			filter := strings.ToLower(strings.TrimSpace(s.query))
			if s.key == prior && query == filter && available == s.ready {
				return
			}
			prior, query, available = s.key, filter, s.ready
			s.filter, s.matches, s.row = query, nil, -1
			syms := s.data.symbols
			if query != "" {
				s.matches = filterInspectorOutline(syms, query)
				filtered := make([]symbols.Symbol, 0, len(s.matches))
				for _, i := range s.matches {
					filtered = append(filtered, syms[i])
				}
				syms = filtered
			}
			rows.Set(syms)
		}
		ui.Watch(a.uiChanges, func(_, _ uint64) { refresh() })
		jump := func(sym symbols.Symbol) {
			key := s.key
			if key.tab == nil || key.tab.ed == nil {
				return
			}
			d := key.tab.ed
			a.post(func() {
				if a.inspector == s && a.activeEditor() == d && d.buf.Version() == key.version {
					a.openSymbolAt(d, sym)
					a.focusColumn()
				}
			})
		}
		ui.Box().Style(style.Padding(6, 7), style.NoShrink(true)).Children(func() {
			field := a.searchField("inspector-query", &s.query, locales.InspectorFilter(), nil, nil)
			field.OnSubmit(func() {
				for _, sym := range rows.Peek() {
					if inspectorSymbolMatches(sym, query) {
						jump(sym)
						break
					}
				}
			})
		})
		ui.Show(func() bool { return len(rows.Get()) == 0 }, func() {
			ui.Text(func() string {
				a.uiChanges()
				switch {
				case !s.ready:
					return locales.InspectorReading()
				case len(s.data.symbols) == 0:
					return locales.InspectorNoSymbols()
				default:
					return locales.InspectorNoMatches()
				}
			}).Style(style.FontSize(12), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.Padding(6, 9))
		}, func() {
			chosen := ui.NewSignal(symbols.Symbol{})
			list := ui.List(rows, func(sym symbols.Symbol) symbols.Symbol { return sym }, func(sym symbols.Symbol, r ui.ListRow) {
				icon, ink := a.symbolIcon(sym.Kind)
				ui.Row().Style(style.Height(22), style.Padding(0, 6, 0, 8+8*float32(min(12, sym.Depth))), style.Gap(6), style.Align(style.Center)).
					Label(sym.Name).OnClick(func() { jump(sym) }).Children(func() {
					ui.Icon(icon).Style(style.FontSize(13), style.TextColor(ink))
					ui.Text(sym.Name).Style(style.FontSize(12.5), style.SingleLine(true), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.text }))
				})
			}).Select(chosen).OnActivate(jump).RowHeight(22).Style(style.Grow(1), style.MinHeight(0))
			list.Element.Key("inspector-outline")
			ui.Watch(chosen.Get, func(sym, _ symbols.Symbol) {
				s.row = slices.Index(rows.Peek(), sym)
			})
		})
	})
}

func inspectorSymbolMatches(sym symbols.Symbol, query string) bool {
	return strings.Contains(strings.ToLower(sym.Name+" "+sym.Detail), query)
}

func filterInspectorOutline(syms []symbols.Symbol, query string) []int {
	visible := make([]bool, len(syms))
	var parents []int
	for i, sym := range syms {
		for len(parents) > 0 && syms[parents[len(parents)-1]].Depth >= sym.Depth {
			parents = parents[:len(parents)-1]
		}
		if inspectorSymbolMatches(sym, query) {
			visible[i] = true
			for j := len(parents) - 1; j >= 0 && !visible[parents[j]]; j-- {
				visible[parents[j]] = true
			}
		}
		parents = append(parents, i)
	}
	var rows []int
	for i, show := range visible {
		if show {
			rows = append(rows, i)
		}
	}
	return rows
}

func projectDocumentSymbols(snap ui.TextSnapshot, uri string, syms []lsp.DocumentSymbol, out []symbols.Symbol, depth int) []symbols.Symbol {
	for _, s := range syms {
		where := s.Selection
		if where == nil && s.Location != nil && s.Location.URI == uri {
			where = &s.Location.Range
		}
		if where == nil || where.Start.Line < 0 || where.Start.Line >= snap.LineCount() {
			continue
		}
		line := where.Start.Line
		start, end := snap.LineRange(line)
		units := snap.UTF16Offset(start)
		lastUnit := snap.UTF16Offset(end)
		toCol := func(pos int) int { return snap.RuneOffset(units+min(max(pos, 0), lastUnit-units)) - start }
		col, last := toCol(where.Start.Character), 0
		if where.End.Line == line {
			last = toCol(where.End.Character)
		}
		kind := ""
		switch s.Kind {
		case 5, 23:
			kind = "class"
		case 6, 9:
			kind = "method"
		case 11:
			kind = "interface"
		case 12:
			kind = "function"
		case 10:
			kind = "enum"
		}
		out = append(out, symbols.Symbol{Name: s.Name, Detail: s.Detail, Kind: kind, Depth: depth, Line: line, Col: col, EndCol: last})
		out = projectDocumentSymbols(snap, uri, s.Children, out, depth+1)
	}
	return out
}

func (a *app) inspectorNote(msg string) {
	ui.Text(msg).Style(style.FontSize(12), style.TextColor(a.pal.muted), style.Padding(6, 9))
}

func (a *app) inspectorInfoView(s *inspector) {
	t := a.activeTab()
	if t == nil || t.ed == nil && t.path() == "" {
		s.clearRead()
		a.inspectorNote(locales.InspectorNoFile())
		return
	}
	path := t.path()
	key := inspectorKey{tab: t, path: path}
	var d *document
	if t.ed != nil && !t.ed.unread() {
		d = t.ed.document
		key.version, key.stamp = d.editVersion(), d.stamp
		key.text, key.paged = true, d.paged != nil
	}
	if s.key != key {
		var read func(context.Context, *inspectorData)
		if d != nil {
			if paged := d.paged; paged != nil {
				read = func(ctx context.Context, data *inspectorData) {
					r, revision, err := paged.OpenReader(ctx)
					if err != nil {
						return
					}
					defer r.Close()
					if revision != key.version {
						return
					}
					in := bufio.NewReaderSize(r, 64<<10)
					data.count.lines = 1
					for {
						value, size, err := in.ReadRune()
						if err != nil {
							data.hasTextCounts = err == io.EOF
							return
						}
						data.count.add(value, size)
					}
				}
			} else {
				snap := d.buf.Snapshot()
				read = func(ctx context.Context, data *inspectorData) {
					w := inspectorCounter{ctx: ctx, count: &data.count}
					_, err := snap.WriteTo(&w)
					data.count.lines = snap.LineCount()
					data.hasTextCounts = err == nil
				}
			}
		}
		a.inspect(s, key, func(ctx context.Context) inspectorData {
			data := inspectorData{}
			if key.stamp != nil {
				data.disk, data.hasDisk = key.stamp.size, true
			} else if path != "" && ctx.Err() == nil {
				if st, err := vfs.Stat(path); err == nil {
					data.disk, data.hasDisk = st.Size(), true
				}
			}
			if read != nil && ctx.Err() == nil {
				read(ctx, &data)
			}
			return data
		})
	}
	ui.ScrollView().Key("inspector-info").Style(style.Grow(1), style.MinHeight(0), style.Padding(7, 9), style.Gap(5)).Children(func() {
		name := t.name()
		if path != "" {
			name = hostPath(path)
		}
		a.inspectorValue(locales.InspectorPath(), name)
		data := s.data
		if data.hasDisk {
			a.inspectorValue(locales.InspectorSize(), sizeText(data.disk))
		}
		if d != nil {
			encoding, ending, mode := d.encoding.label(), lineEndingLabel(d.ending), locales.InspectorFull()
			if page := d.paged; page != nil {
				mode = locales.InspectorPaged()
				if page.BOM() {
					encoding = utf8BOMText.label()
				}
				switch page.LineEnding() {
				case text.CRLF:
					ending = "CRLF"
				case text.CR:
					ending = "CR"
				case text.Mixed:
					ending = locales.InspectorMixedEndings()
				}
			}
			lang := locales.InspectorPlainText()
			if detected := t.ed; detected.hl != nil && highlight.Name(detected.hl.Lexer()) != "" {
				lang = highlight.Name(detected.hl.Lexer())
			}
			a.inspectorValue(locales.InspectorLanguage(), lang)
			a.inspectorValue(locales.InspectorEncoding(), encoding)
			a.inspectorValue(locales.InspectorLineEnding(), ending)
			a.inspectorValue(locales.InspectorMode(), mode)
			if data.hasTextCounts {
				a.inspectorValue(locales.InspectorLines(), strconv.Itoa(data.count.lines))
				a.inspectorValue(locales.InspectorWords(), strconv.Itoa(data.count.words))
				a.inspectorValue(locales.InspectorCharacters(), strconv.Itoa(data.count.characters))
				a.inspectorValue(locales.InspectorBytes(), strconv.FormatInt(data.count.bytes, 10))
			}
		}
		if !s.ready {
			a.inspectorNote(locales.InspectorReading())
		}
	})
}

type inspectorCounts struct {
	lines, words int
	characters   int
	bytes        int64
	inWord, cr   bool
}

func (c *inspectorCounts) add(r rune, size int) {
	c.bytes += int64(size)
	if r != '\n' || !c.cr {
		c.characters++
	}
	if r == '\r' || r == '\n' && !c.cr {
		c.lines++
	}
	c.cr = r == '\r'
	word := !unicode.IsSpace(r)
	if word && !c.inWord {
		c.words++
	}
	c.inWord = word
}

type inspectorCounter struct {
	ctx   context.Context
	count *inspectorCounts
}

func (w *inspectorCounter) Write(b []byte) (int, error) { return w.WriteString(string(b)) }

func (w *inspectorCounter) WriteString(s string) (int, error) {
	if err := w.ctx.Err(); err != nil {
		return 0, err
	}
	for _, r := range s {
		w.count.add(r, 0)
	}
	w.count.bytes += int64(len(s))
	return len(s), nil
}

func (a *app) inspectorValue(label, value string) {
	p := a.pal
	ui.Column().Style(style.Width(style.Fill), style.MinWidth(0), style.Padding(2, 1), style.Gap(1)).Children(func() {
		ui.Text(label).Style(style.FontSize(11), style.TextColor(p.muted), style.SingleLine(true))
		ui.Text(value).Style(style.FontSize(12), style.TextColor(p.text), style.SingleLine(true)).Tooltip(value)
	})
}

func (a *app) inspectorHelpView() {
	p := a.pal
	cmds := a.commands()
	ui.ScrollView().Key("inspector-help").Style(style.Grow(1), style.MinHeight(0), style.Padding(4, 8)).Children(func() {
		for _, id := range []string{"go.commands", "go.quickOpen", "file.switchProject", "view.splitRight", "view.splitDown",
			"view.zoomPane", "view.equalizePanes", "go.mruNext", "go.mruPrevious", "file.reopenClosed", "view.revealExplorer",
			"view.panel", "sel.expand", "sel.shrink", "go.back", "go.forward", "view.inspector"} {
			for _, cmd := range cmds {
				if cmd.id != id {
					continue
				}
				keys := a.keyHint(id)
				if keys == "" {
					keys = locales.InspectorUnbound()
				}
				ui.Row().Key(id).Style(style.Height(22), style.Gap(5), style.Align(style.Center)).Children(func() {
					ui.Text(cmd.label).Style(style.Grow(1), style.SingleLine(true), style.FontSize(12), style.TextColor(p.text)).Tooltip(cmd.label)
					ui.Text(keys).Style(style.NoShrink(true), style.FontSize(11), style.TextColor(p.muted))
				})
				break
			}
		}
	})
}
