package main

import (
	"fmt"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/internal/symbols"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// quickOpen is the state of the quick open box: files by fuzzy name or
// by path, ":n" for a line of the document shown, or "@" for its symbols.
type quickOpen struct {
	syms    symbolCache
	open    bool
	query   string
	results []workspace.Match
	sel     int
	shown   string // the query the results are of
	path    string // the file the query shown names by its path, if any
	pathAt  [2]int // the line and column after that path, if any
	probe   quickPathProbe
	stale   bool
	// extendedPalette is whether the cache holds rows tied to this opening.
	extendedPalette bool
	used            []string // the commands the palette ran last, the last first
}

// resetResults reveals the new Return target after filtering, including
// when the old list was scrolled far below its first row.
func (q *quickOpen) resetResults(query string) {
	q.shown, q.stale, q.sel = query, false, 0
}

func (a *app) openQuick(query string) {
	a.clearWavePalette()
	a.cancelEditorFocus()
	q := &a.quick
	q.probe.epoch++
	a.picksOpened++
	q.open, q.query, q.sel, q.stale = true, query, 0, true
	a.refreshQuickPath()
	if a.index == nil {
		a.indexRead.Invalidate()
	}
	a.refreshIndex()
	a.changed()
}

func (a *app) closeQuick() {
	a.clearWavePalette()
	a.quick.probe.epoch++
	a.quick.open = false
	a.refreshQuickPath()
	if a.focus != paneTerminal {
		a.focusColumn()
	}
	a.changed()
}

func (a *app) clearWavePalette() {
	if a.quick.extendedPalette {
		a.palette = nil
		a.quick.extendedPalette = false
		a.quick.results = nil
		a.quick.stale = true
	}
}

// gotoLine parses ":n" or ":n:c", 1-based.
func gotoLine(query string) (line, col int, ok bool) {
	rest, found := strings.CutPrefix(strings.TrimSpace(query), ":")
	if !found {
		return 0, 0, false
	}
	parts := strings.SplitN(rest, ":", 2)
	n, err := strconv.Atoi(strings.TrimSpace(parts[0]))
	if err != nil {
		return 0, 0, rest == ""
	}
	if len(parts) == 2 {
		col, _ = strconv.Atoi(strings.TrimSpace(parts[1]))
	}
	return n, col, true
}

// quickPathName is the file of this machine that a query names by an
// absolute or ~/ path, which quick open offers in place of the folder's
// matches once probeQuickPath finds it, with a :line or :line:column
// after it. The path may be quoted or shell-escaped, as pasted from a
// terminal. It is "" for any other query, or a folder on a host, whose
// paths are the host's. It only parses text; it must never touch the
// filesystem.
func quickPathName(root, query string) string {
	if remote.Is(root) {
		return ""
	}
	name := strings.TrimSpace(query)
	if len(name) >= 2 && (name[0] == '\'' || name[0] == '"') && name[len(name)-1] == name[0] {
		name = name[1 : len(name)-1]
	} else if filepath.Separator != '\\' && strings.Contains(name, `\`) {
		var b strings.Builder
		for i := 0; i < len(name); i++ {
			if name[i] == '\\' && i+1 < len(name) {
				i++
			}
			b.WriteByte(name[i])
		}
		name = b.String()
	}
	if rest, ok := strings.CutPrefix(name, "~"); ok && rest != "" && os.IsPathSeparator(rest[0]) {
		home := homeDir()
		if home == "" {
			return ""
		}
		name = filepath.Join(home, rest[1:])
	}
	if !remote.IsAbs(name) {
		return ""
	}
	return remote.Clean(name)
}

type quickMode int

const (
	quickFiles quickMode = iota
	quickLine
	quickSymbol
	quickCommand
)

func quickQuery(query string) (quickMode, string) {
	query = strings.TrimLeft(query, " ")
	switch {
	case strings.HasPrefix(query, ">"):
		return quickCommand, query[1:]
	case strings.HasPrefix(query, "@"):
		return quickSymbol, query[1:]
	}
	if _, _, ok := gotoLine(query); ok {
		return quickLine, query
	}
	return quickFiles, query
}

func (a *app) quickOpenView() {
	ui.Watch(a.uiChanges, func(_, _ uint64) { a.refreshQuickPath() })
	ui.Show(func() bool { a.uiChanges(); return a.quick.open }, a.quickSheet)
}

func (a *app) quickSheet() {
	c, q := ui.Current(), &a.quick
	value := ui.NewSignal(q.query)
	results := ui.NewSignal(uint64(0))
	var files []string
	var entries []paletteEntry
	var syms []symbols.Symbol
	refresh := func() {
		mode, query := quickQuery(q.query)
		if mode != quickCommand {
			a.clearWavePalette()
		}
		key := q.query
		switch mode {
		case quickCommand:
			entries, key = a.paletteEntries(), ">"+query
		case quickSymbol:
			key = "@" + query
		}
		if q.stale || q.shown != key {
			switch mode {
			case quickCommand:
				q.results = a.commandResults(entries, query)
			case quickSymbol:
				all, names := a.documentSymbols()
				syms = all
				q.results = workspace.Fuzzy(names, query, 200)
			case quickLine:
				q.results = nil
			default:
				q.path, q.pathAt = q.probe.result.name, q.probe.result.at
				files = a.index
				if q.path != "" {
					files = []string{filepath.ToSlash(shortenIn(q.path, homeDir()))}
					q.results = []workspace.Match{{Index: 0}}
				} else {
					q.results = workspace.Fuzzy(files, q.query, 60)
					if strings.TrimSpace(q.query) == "" {
						q.results = a.recentFirst(q.results)
					}
				}
			}
			q.resetResults(key)
			results.Update(func(n uint64) uint64 { return n + 1 })
		}
	}
	ui.Watch(a.uiChanges, func(_, _ uint64) {
		value.Set(q.query)
		refresh()
	})
	ui.Watch(value.Get, func(query, _ string) {
		if q.query != query {
			q.query = query
			a.refreshQuickPath()
			refresh()
			a.changed()
		}
	})
	title := func() string {
		switch mode, _ := quickQuery(value.Get()); mode {
		case quickCommand:
			return locales.PaletteLabel()
		case quickSymbol:
			return locales.SymbolLabel()
		default:
			return locales.QuickOpenLabel()
		}
	}
	placeholder := func() string {
		switch mode, _ := quickQuery(value.Get()); mode {
		case quickCommand:
			return locales.PalettePlaceholder()
		case quickSymbol:
			return locales.SymbolPlaceholder()
		}
		a.uiChanges()
		if a.root == "" {
			return locales.QuickTypeForCommands()
		}
		return locales.QuickSearchFiles()
	}
	a.modalSheet(func() bool { a.closeQuick(); return true }, func(box ui.Element) {
		box.Style(style.Width(600), style.Overflow(style.Clip)).Label(title)
		choose := func(i int, side bool) {
			mode, _ := quickQuery(q.query)
			if mode == quickFiles && (q.probe.key != a.quickPathKey() || q.probe.pending) {
				return
			}
			if mode == quickLine {
				if line, col, _ := gotoLine(q.query); line > 0 && a.textEditor() != nil {
					q.open = false
					a.goToLine(line, col)
					a.changed()
					return
				}
			}
			if i < 0 || i >= len(q.results) {
				shake(box, c.Now())
				return
			}
			match := q.results[i]
			switch mode {
			case quickCommand:
				id := entries[match.Index].id
				a.rememberCommand(id)
				a.closeQuick()
				a.post(func() { a.run(id) })
			case quickSymbol:
				q.open = false
				sym := syms[match.Index]
				a.editActive(func(d *editor) { a.goToSymbol(d, sym) })()
			case quickFiles:
				file := q.path
				if file == "" {
					file = inDir(a.root, files[match.Index])
				}
				q.open = false
				if side {
					a.openFileToSide(file)
				} else {
					a.openFile(file, true)
				}
				if line := q.pathAt[0]; q.path != "" && line > 0 {
					if d := a.activeEditor(); d != nil && d.path == file {
						a.goToLine(line, q.pathAt[1])
					}
				}
			}
			a.changed()
		}
		box.Children(func() {
			a.pickerTextField(value, "quick-input", title, placeholder, func() *ui.SVG {
				mode, _ := quickQuery(value.Get())
				switch mode {
				case quickCommand:
					return iconCommand()
				case quickSymbol:
					return iconHash()
				default:
					return iconSearch()
				}
			}, nil, func(k ui.TextKey) bool {
				switch k.Key {
				case ui.KeyDown:
					q.sel = min(q.sel+1, max(0, len(q.results)-1))
				case ui.KeyUp:
					q.sel = max(q.sel-1, 0)
				case ui.KeyEnter:
					choose(q.sel, k.Mods&ui.Cmd != 0)
					return true
				default:
					return false
				}
				a.changed()
				return true
			})
			ui.DynamicOn(results.Get, func(_ uint64) {
				mode, query := quickQuery(q.query)
				if len(q.results) == 0 {
					ui.Text(func() string { a.uiChanges(); return a.quickEmpty(mode) }).Style(style.FontSize(13), style.TextColor(a.pal.muted), style.Padding(12, 16))
				} else {
					key := "quick-results"
					switch mode {
					case quickCommand:
						key = "quick-commands"
					case quickSymbol:
						key = "quick-symbols"
					}
					ui.ScrollView().Key(key).Style(style.MaxHeight(380), style.Padding(6)).Children(func() {
						for i, m := range q.results {
							selected := func() bool { a.uiChanges(); return q.sel == i }
							pick := func(_ ui.Modifiers) { choose(i, false) }
							switch mode {
							case quickCommand:
								entry := entries[m.Index]
								a.pickerOption("cmd:"+entry.id, entry.title, selected, pick, func() { a.commandRow(entry, m.Positions) }).Style(style.MinHeight(30))
							case quickSymbol:
								sym := syms[m.Index]
								a.pickerOption(fmt.Sprintf("sym:%d:%s", sym.Line, sym.Name), sym.Name, selected, pick, func() { a.symbolRow(sym, m.Positions, query == "") })
							default:
								file := files[m.Index]
								a.pickerOption(file, file, selected, pick, func() { a.quickRow(file, m.Positions) })
							}
						}
					})
				}
				switch mode {
				case quickCommand:
					a.quickFooter(false, locales.QuickRunAction(), "", false, false)
				case quickSymbol:
					a.quickFooter(false, locales.QuickGoToAction(), "", false, false)
				default:
					typed := strings.TrimSpace(q.query) != ""
					a.quickFooter(mode == quickLine, locales.QuickOpenAction(), "", a.root != "" && !typed, typed && len(q.results) > 0)
				}
			})
		})
	})
}

func (a *app) pickerTextField(value *ui.Signal[string], key string, title, placeholder func() string, icon func() *ui.SVG, change func(), onKey func(ui.TextKey) bool, after ...func()) {
	ui.Row().Style(style.Padding(10, 14), style.Gap(10), style.Align(style.Center), style.BorderWidth(0, 0, 1, 0),
		style.BorderColor(func() style.Color { a.uiChanges(); return a.pal.border }),
	).Children(func() {
		ui.DynamicOn(icon, func(mark *ui.SVG) {
			ui.Icon(mark).Style(style.FontSize(15), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }))
		})
		in := ui.TextInputBase(value).Placeholder(placeholder).OnChange(change).OnTextKey(onKey)
		in.ReadOnly(func() bool { a.uiChanges(); return a.chording() })
		a.textKeys(in.Element).Key(key).Style(style.Grow(1), style.FontSize(14)).AutoFocus().Label(title)
		for _, extra := range after {
			extra()
		}
	})
}

func (a *app) pickerOption(key any, label string, selected func() bool, choose func(ui.Modifiers), content func()) ui.Element {
	c := ui.Current()
	row := ui.ButtonBase().Key(key).Style(style.Padding(5, 10), style.Gap(10), style.Radius(6), style.Justify(style.Start), style.Align(style.Center),
		style.Dynamic(func() style.Attr {
			if selected() {
				return style.Of()
			}
			return style.Hover(style.Background(a.pal.hover))
		}), hoverFade,
	).Label(label).OnClick(func() { choose(c.Modifiers()) })
	row.Children(func() {
		ui.Show(selected, func() { a.pickMark(true) }, func() { a.pickMark(false) })
		content()
	})
	ui.Watch(selected, func(on, _ bool) {
		if on {
			row.ScrollIntoView(ui.ScrollIntoViewOptions{})
		}
	})
	return row
}

func (a *app) quickEmpty(mode quickMode) string {
	switch mode {
	case quickCommand:
		return locales.PaletteNoMatches()
	case quickSymbol:
		if a.activeEditor() == nil {
			return locales.SymbolNoFile()
		}
		return locales.SymbolNoMatches()
	case quickLine:
		if d := a.activeEditor(); d != nil {
			line, col, _ := gotoLine(a.quick.query)
			switch {
			case line > 0 && col > 0:
				return locales.QuickGoToLineCol(line, col)
			case line > 0:
				return locales.QuickGoToLineN(line)
			default:
				return locales.QuickLineRange(d.buf.LineCount())
			}
		}
		return locales.QuickLineNoFile()
	}
	q := &a.quick
	switch {
	case q.probe.pending:
		return locales.QuickPathChecking()
	case q.probe.result.err != nil:
		return locales.QuickPathError()
	case q.probe.name != "":
		return locales.QuickPathMissing()
	case a.root == "":
		return locales.QuickNoFolder()
	case a.indexRead.Running() && a.index == nil:
		return locales.QuickIndexing()
	default:
		return locales.QuickNoFiles()
	}
}

// quickFooter shows the keys of quick open, and at its end a tip, or with
// prefixes the prefixes that make quick open search something else, or
// with side the key that opens a file to the side.
func (a *app) quickFooter(isLine bool, open, tip string, prefixes, side bool) {
	p := a.pal
	ui.Row().Style(style.Height(30), style.Padding(0, 14), style.Gap(14), style.Align(style.Center), style.Background(p.hover), style.BorderColor(p.border), style.BorderWidth(1, 0, 0, 0)).Children(func() {
		hint := func(keys, label string) {
			ui.Row().Style(style.Gap(6), style.Align(style.Center)).Children(func() {
				a.keycaps(keys)
				ui.Text(label).Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true))
			})
		}
		if isLine {
			hint("⏎", locales.QuickGoToLine())
		} else {
			hint("↑↓", locales.QuickNavigate())
			hint("⏎", open)
		}
		hint("esc", locales.QuickClose())
		ui.Spacer()
		switch {
		case isLine:
		case tip != "":
			ui.Text(tip).Style(style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true))
		case side:
			hint(keyText("CmdOrCtrl+Enter"), locales.QuickOpenToSide())
		case prefixes:
			hint(">", locales.QuickCommands())
			hint(":", locales.QuickLine())
			hint("@", locales.QuickSymbol())
		}
	})
}

// quickRow shows a file of the results: its name with the characters the
// query matched in the accent color, and its folder.
func (a *app) quickRow(rel string, positions []int) {
	p := a.pal
	base := strings.LastIndexByte(rel, '/') + 1
	icon, col := fileIcon(p, rel)
	iconElement(icon, 15, col)
	ui.Spans(a.matchSpans(rel[base:], base, positions, p.text)).Style(style.FontSize(13), style.SingleLine(true), style.NoShrink(true))
	if dir := path.Dir(rel); dir != "." {
		ui.Spans(a.matchSpans(dir, 0, positions, p.faint)).Style(style.FontSize(12), style.SingleLine(true), style.Shrink(1))
	}
}

// matchSpans is s, which starts at from of the text matched, with the
// characters at positions in the accent color. The positions are byte
// offsets, in order: walk them along the text.
func (a *app) matchSpans(s string, from int, positions []int, normal style.Color) []ui.Span {
	p := a.pal
	out := make([]ui.Span, 0, 4)
	k := 0
	lastMatch := false
	for i, r := range s {
		for k < len(positions) && positions[k] < from+i {
			k++
		}
		on := k < len(positions) && positions[k] == from+i
		if n := len(out); n > 0 && lastMatch == on {
			out[n-1].Text += string(r)
			continue
		}
		sp := ui.Span{Text: string(r), Style: style.TextColor(normal)}
		if on {
			sp.Style = style.Of(style.TextColor(p.accent), style.FontWeight(650))
		}
		out = append(out, sp)
		lastMatch = on
	}
	return out
}

// goToLine moves the caret to a line (and column) of the document shown,
// 1-based.
func (a *app) goToLine(line, col int) {
	d := a.textEditor()
	if d == nil {
		return
	}
	d.goToLine(line, col)
}

func (d *editor) goToLine(line, col int) {
	if d.unread() {
		// Loading may finish after the user has focused another view.
		d.loadedTarget = func(ed *editor) { ed.selectLine(line, col) }
		return
	}
	d.selectLine(line, col)
	d.area.Focus(ui.FocusOptions{PreventScroll: true})
}

// whenRead runs fn on the editor now, or once its file is read, in place
// of a target asked for before.
func (d *editor) whenRead(fn func(*editor)) {
	if d.unread() {
		d.loadedTarget = fn
		return
	}
	fn(d)
}

func (d *editor) selectLine(line, col int) {
	if d.paged != nil {
		if err := d.selectPagedLine(line, col); err != nil {
			d.pagedView().err = err
		}
		if d.requestFrame != nil {
			d.requestFrame()
		}
		return
	}
	snap := d.buf.Snapshot()
	l := max(0, min(line-1, snap.LineCount()-1))
	s, e := snap.LineRange(l)
	at := min(s+max(col-1, 0), e)
	d.selectRange(at, at, true)
	d.lightLanding()
}

// recentFirst puts the files shown last before the others, as quick open
// lists them before anything is typed, the one shown now after the rest of
// them, as it is the one the user is leaving.
func (a *app) recentFirst(results []workspace.Match) []workspace.Match {
	if a.tree == nil {
		// Without a folder there is no index for recent files to lead.
		return results
	}
	// Find the recent files in the index, without a map of all of it.
	at := make(map[string]int, len(a.recent))
	for _, p := range a.recent {
		at[a.tree.Rel(p)] = -1
	}
	for i, f := range a.index {
		if j, ok := at[f]; ok && j < 0 {
			at[f] = i
		}
	}
	for f, i := range at {
		if i < 0 {
			delete(at, f)
		}
	}
	var out []workspace.Match
	seen := map[int]bool{}
	for n, p := range a.recent {
		if n == 0 && len(a.recent) > 1 {
			continue
		}
		if i, ok := at[a.tree.Rel(p)]; ok && !seen[i] {
			out = append(out, workspace.Match{Index: i})
			seen[i] = true
		}
	}
	if len(a.recent) > 1 {
		if i, ok := at[a.tree.Rel(a.recent[0])]; ok {
			out = append(out, workspace.Match{Index: i})
			seen[i] = true
		}
	}
	for _, m := range results {
		if !seen[m.Index] {
			out = append(out, m)
		}
	}
	return out[:min(len(out), 60)]
}

// symbolRow shows a symbol of the results: its kind, its name with the
// characters the query matched in the accent color, its declaration and
// its line. Listed in order, symbols are indented as in the document.
func (a *app) symbolRow(sym symbols.Symbol, positions []int, nested bool) {
	p := a.pal
	if nested && sym.Depth > 0 {
		ui.Box().Style(style.Width(float32(min(sym.Depth, 24))*4), style.NoShrink(true))
	}
	icon, col := a.symbolIcon(sym.Kind)
	ui.Icon(icon).Style(style.FontSize(14), style.TextColor(col))
	ui.Spans(a.matchSpans(sym.Name, 0, positions, p.text)).Style(style.FontSize(13), style.SingleLine(true), style.NoShrink(true))
	ui.Text(sym.Detail).Style(style.FontSize(12), style.Font(a.font.family), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1), style.Grow(1), style.MinWidth(0))
	ui.Text(fmt.Sprint(sym.Line+1)).Style(style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true), style.NoShrink(true))
}
