package main

import (
	"bufio"
	"context"
	"io"
	"strconv"
	"strings"
	"time"
	"unicode"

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
	pane    ui.Handle
	focused bool
	query   string
	filter  string
	matches []int
	list    ui.ListState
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
		s.list.Selected = &s.row
		a.inspector = s
	}
	a.host.menuChanged()
	a.invalidate()
}

func (a *app) inspectorView(c *ui.Context, s *inspector) {
	p := a.pal
	width, _ := c.Size()
	box := ui.Column(c.Key("inspector")).Width(min(264, max(160, width/3))).MinHeight(0).
		Shrink(0).Background(p.chrome).BorderWidth(0, 0, 0, 1).BorderColor(p.border).
		Label(locales.Inspector()).Bind(&s.pane)
	s.focused = s.pane.FocusWithin(c)
	box.Children(func() {
		ui.Row(c).Height(28).Padding(0, 4, 0, 10).AlignItems(ui.Center).Gap(4).Children(func() {
			ui.Text(c, locales.Inspector()).FontSize(12).FontWeight(600).Grow(1).TextColor(p.muted)
			if a.iconButton(c.Key("inspector-close"), iconX, a.withKey(locales.CmdViewInspector(), "view.inspector"), false).Clicked() {
				a.post(a.toggleInspector)
			}
		})
		ui.Row(c.Key("inspector-pages")).Padding(0, 5, 4, 5).Gap(2).BorderWidth(0, 0, 1, 0).BorderColor(p.border).
			Children(func() {
				for i, label := range []string{locales.InspectorOutline(), locales.InspectorFileInfo(), locales.InspectorQuickHelp()} {
					page := inspectorPage(i)
					tab := ui.ButtonBase(c.Key(i)).Height(24).Basis(0).MinWidth(0).Grow(1).Radius(5).AlignItems(ui.Center).
						Label(label).Selected(page == s.page).Transition(hoverFade)
					switch {
					case page == s.page:
						tab.Background(p.active)
					case tab.Hovered():
						tab.Background(p.hover)
					}
					tab.Children(func() { ui.Text(c, label).FontSize(11.5).SingleLine().TextColor(p.text) })
					if tab.Clicked() && s.page != page {
						s.clearRead()
						s.page = page
					}
				}
			})
		switch s.page {
		case inspectorOutline:
			a.inspectorOutlineView(c, s)
		case inspectorFileInfo:
			a.inspectorInfoView(c, s)
		case inspectorQuickHelp:
			a.inspectorHelpView(c)
		}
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

func (a *app) inspectorOutlineView(c *ui.Context, s *inspector) {
	tab := a.activeTab()
	if tab == nil || tab.ed == nil || tab.ed.unread() || tab.ed.paged != nil {
		s.clearRead()
		a.inspectorNote(c, locales.InspectorNoSymbols())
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

	var field ui.Element
	ui.Box(c).Padding(6, 7).Shrink(0).Children(func() {
		field = a.searchField(c, "inspector-query", &s.query, locales.InspectorFilter(), nil, nil)
	})
	syms := s.data.symbols
	query := strings.ToLower(strings.TrimSpace(s.query))
	if s.ready && query != s.filter {
		s.filter, s.matches, s.row = query, nil, -1
		if query != "" {
			s.matches = filterInspectorOutline(syms, query)
		}
	}
	n := len(syms)
	if query != "" {
		n = len(s.matches)
	}
	switch {
	case !s.ready:
		a.inspectorNote(c, locales.InspectorReading())
		return
	case len(syms) == 0:
		a.inspectorNote(c, locales.InspectorNoSymbols())
		return
	case n == 0:
		a.inspectorNote(c, locales.InspectorNoMatches())
		return
	}
	at := func(i int) symbols.Symbol {
		if query != "" {
			i = s.matches[i]
		}
		return syms[i]
	}
	p := a.pal
	base := c.Theme()
	quiet := *base
	quiet.Accent, quiet.AccentText, quiet.SurfaceHover = p.active, p.text, p.hover
	c.SetTheme(&quiet)
	jump := func(sym symbols.Symbol) {
		a.post(func() {
			if a.inspector == s && a.activeEditor() == d && d.buf.Version() == key.version {
				a.openSymbolAt(d, sym)
				a.focusColumn()
			}
		})
	}
	list := ui.List(c.Key("inspector-outline"), &s.list, n, func(i int) {
		sym := at(i)
		icon, ink := a.symbolIcon(sym.Kind)
		row := ui.Row(c).Height(22).Padding(0, 6, 0, 8+8*float32(min(12, sym.Depth))).Gap(6).AlignItems(ui.Center).Label(sym.Name)
		if row.Clicked() {
			jump(sym)
		}
		row.Children(func() {
			ui.Icon(c, icon).FontSize(13).TextColor(ink)
			ui.Text(c, sym.Name).FontSize(12.5).SingleLine().TextColor(p.text)
		})
	}).Grow(1).MinHeight(0)
	c.SetTheme(base)
	if list.Submitted() && s.row >= 0 && s.row < n {
		jump(at(s.row))
	} else if field.Submitted() {
		for i := range n {
			if sym := at(i); inspectorSymbolMatches(sym, query) {
				jump(sym)
				break
			}
		}
	}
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

func (a *app) inspectorNote(c *ui.Context, msg string) {
	ui.Text(c, msg).FontSize(12).TextColor(a.pal.muted).Padding(6, 9)
}

func (a *app) inspectorInfoView(c *ui.Context, s *inspector) {
	t := a.activeTab()
	if t == nil || t.ed == nil && t.path() == "" {
		s.clearRead()
		a.inspectorNote(c, locales.InspectorNoFile())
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
	ui.Scroll(c.Key("inspector-info")).Grow(1).MinHeight(0).Padding(7, 9).Gap(5).Children(func() {
		name := t.name()
		if path != "" {
			name = hostPath(path)
		}
		a.inspectorValue(c, locales.InspectorPath(), name)
		data := s.data
		if data.hasDisk {
			a.inspectorValue(c, locales.InspectorSize(), sizeText(data.disk))
		}
		if d != nil {
			encoding, ending, mode := d.encoding.label(), "LF", locales.InspectorFull()
			if d.crlf {
				ending = "CRLF"
			}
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
			a.inspectorValue(c, locales.InspectorLanguage(), lang)
			a.inspectorValue(c, locales.InspectorEncoding(), encoding)
			a.inspectorValue(c, locales.InspectorLineEnding(), ending)
			a.inspectorValue(c, locales.InspectorMode(), mode)
			if data.hasTextCounts {
				a.inspectorValue(c, locales.InspectorLines(), strconv.Itoa(data.count.lines))
				a.inspectorValue(c, locales.InspectorWords(), strconv.Itoa(data.count.words))
				a.inspectorValue(c, locales.InspectorCharacters(), strconv.Itoa(data.count.characters))
				a.inspectorValue(c, locales.InspectorBytes(), strconv.FormatInt(data.count.bytes, 10))
			}
		}
		if !s.ready {
			a.inspectorNote(c, locales.InspectorReading())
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

func (a *app) inspectorValue(c *ui.Context, label, value string) {
	p := a.pal
	ui.Column(c).FillWidth().MinWidth(0).Padding(2, 1).Gap(1).Children(func() {
		ui.Text(c, label).FontSize(11).TextColor(p.muted).SingleLine()
		ui.Text(c, value).FontSize(12).TextColor(p.text).SingleLine().Tooltip(value)
	})
}

func (a *app) inspectorHelpView(c *ui.Context) {
	p := a.pal
	cmds := a.commands()
	ui.Scroll(c.Key("inspector-help")).Grow(1).MinHeight(0).Padding(4, 8).Children(func() {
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
				ui.Row(c.Key(id)).Height(22).Gap(5).AlignItems(ui.Center).Children(func() {
					ui.Text(c, cmd.label).Grow(1).SingleLine().FontSize(12).TextColor(p.text).Tooltip(cmd.label)
					ui.Text(c, keys).Shrink(0).FontSize(11).TextColor(p.muted)
				})
				break
			}
		}
	})
}
