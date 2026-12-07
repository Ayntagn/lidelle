package main

import (
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/highlight"
	"lidelle/internal/settings"
	"lidelle/locales"
)

// The Table view of a file of JSON Lines: a row a line, a column a key,
// with the chosen row whole below. It reads the document's text, so that
// what is edited as source, a remote file and one read again all show.

// jsonlQuickMax is the most of a text, in runes, indexed on the main
// thread for the first frame to show rows; the rest comes from the
// background.
const jsonlQuickMax = 256 << 10

// jsonlCopiedFor is how long the details' Copy button shows a check
// after it copied.
const jsonlCopiedFor = 1500 * time.Millisecond

// jsonlHitsMax is the most matches of the filter a cell or the details
// mark.
const jsonlHitsMax = 200

// jsonlPrettyMax is the most of a row's pretty JSON its details show, in
// bytes; Show in Source has the rest.
const jsonlPrettyMax = 256 << 10

// jsonlWant is what the rows shown are of: the text's version, the
// filter's query, the values it keeps or hides, as whereKey has them, and
// the sort.
type jsonlWant struct {
	version uint64
	query   string
	where   string
	sort    string
	desc    bool
}

// jsonlWash is a cell just copied: of row, and of the column of id, or
// every cell of the row for "", copied at at; fresh until the next frame
// gives it its time.
type jsonlWash struct {
	row   int32
	id    string
	at    time.Time
	fresh bool
}

// jsonlTable is the state of a Table view.
type jsonlTable struct {
	ix *jsonlIndex
	// shown is what view is of, asked what the read on its way is of,
	// reading whether one is, since when.
	shown, asked jsonlWant
	reading      bool
	readingAt    time.Time
	gen          atomic.Int64
	// view is the rows shown, in their order, nil for all in the file's.
	view []int32
	// keys are what the rows sort by, of the index and the column keysOf.
	keys   []jsonlSortKey
	keysOf string
	keysIx *jsonlIndex

	cols []*jsonlColumn
	// widths are the columns' widths, by ID, as the table first gave them.
	widths    map[string]float32
	ends      map[string]bool // columns of numbers, aligned to their end
	expanding map[string]bool

	list       jsonlList
	chosen     *ui.Set[int]
	row        int // the row chosen, in view, -1 for none
	sort       ui.SortOrder
	query      string
	input      ui.Element
	filter     *ui.TextInputElement
	filterText *ui.Signal[string]
	wantFind   bool
	// where are the values the rows are filtered by, besides query.
	where []jsonlWhere

	// cells keep the cells of the rows shown lately, by row, for the
	// columns of cellsOf.
	cells   map[int32][]jsonlCell
	cellsOf []*jsonlColumn

	details bool
	// split is the share of the room the rows take, in percent.
	split *ui.Signal[float32]
	// pretty is the chosen row's text indented, of prettyOf.
	pretty   []ui.Span
	prettyOf string
	// prettyText is the text of pretty, and markAt where the member of
	// the chosen field starts in it, -1 for none.
	prettyText string
	markAt     int
	// prettyScroll is the details' scrolling, and revealed the row and the
	// field they last scrolled to.
	prettyScroll *ui.ScrollState
	revealed     string
	// copied is when the line was last copied, which the details' Copy
	// button says.
	copied time.Time
	// wash is the cell copied last, which shows it for a moment.
	wash jsonlWash

	// line is the line of the file to show once indexed, -1 for none.
	line int
}

type jsonlList struct {
	mediaList
	Cells ui.ColumnRange
}

func newJSONLTable() *jsonlTable {
	return &jsonlTable{
		row: -1, line: -1, details: true,
		split: ui.NewSignal(float32(64)), chosen: ui.NewSet[int](),
		prettyScroll: ui.NewScrollState(),
	}
}

func (t *jsonlTable) indexOfRow(row int32) int {
	if t.view != nil {
		return slices.Index(t.view, row)
	}
	if row >= 0 && int(row) < t.count() {
		return int(row)
	}
	return -1
}

// rowAt returns the row of the index row i of the view is.
func (t *jsonlTable) rowAt(i int) int32 {
	if t.view != nil {
		return t.view[i]
	}
	return int32(i)
}

// count is how many rows the view shows.
func (t *jsonlTable) count() int {
	if t.ix == nil {
		return 0
	}
	if t.view != nil {
		return len(t.view)
	}
	return t.ix.rows()
}

// column returns the column of id, nil for none.
func (t *jsonlTable) column(id string) *jsonlColumn {
	for _, col := range t.cols {
		if col.id == id {
			return col
		}
	}
	return nil
}

// shownColumns are the columns the table shows, in the order they come.
func (t *jsonlTable) shownColumns() []*jsonlColumn {
	var out []*jsonlColumn
	for _, col := range t.cols {
		if !col.hidden && !col.expanded {
			out = append(out, col)
		}
	}
	return out
}

// hiddenColumns are the columns the person can show again.
func (t *jsonlTable) hiddenColumns() []*jsonlColumn {
	var out []*jsonlColumn
	for _, col := range t.cols {
		if col.hidden && !col.expanded {
			out = append(out, col)
		}
	}
	return out
}

// want is what the rows are to show now.
func (t *jsonlTable) want(version uint64) jsonlWant {
	return jsonlWant{version: version, query: t.query, where: whereKey(t.where), sort: t.sort.Column, desc: t.sort.Descending}
}

// followJSONL keeps a table's rows those of its document's text, its
// filter and its sort: at once for a small text, and from the background
// for the rest, the rows shown until then staying.
func (a *app) followJSONL(v *viewer) {
	t, snap := v.jsonl, v.doc.buf.Snapshot()
	want := t.want(snap.Version())
	if want == t.shown || t.reading && want == t.asked {
		return
	}
	if t.ix == nil {
		if snap.Len() <= jsonlQuickMax {
			a.applyJSONL(t, readJSONL(snap.String(), nil, &jsonlRead{}, want, t.where, func() bool { return false }))
			return
		}
		// The head of the text, for the first frame.
		head := snap.Slice(0, jsonlQuickMax)
		if nl := strings.LastIndexByte(head, '\n'); nl > 0 {
			head = head[:nl+1]
		}
		ix := indexJSONL(head)
		ix.partial = true
		a.applyJSONL(t, &jsonlRead{ix: ix, want: jsonlWant{version: ^uint64(0)}})
	}
	gen := t.gen.Add(1)
	t.asked, t.reading, t.readingAt = want, true, time.Now()
	ix := t.ix
	if ix != nil && (ix.partial || t.shown.version != want.version) {
		ix = nil
	}
	had := jsonlRead{ix: t.keysIx, keys: t.keys, keysOf: t.keysOf}
	where := slices.Clone(t.where)
	bg.Go(func() {
		defer recoverCrash()
		stop := func() bool { return t.gen.Load() != gen }
		text := ""
		if ix == nil {
			text = snap.String()
		}
		r := readJSONL(text, ix, &had, want, where, stop)
		a.post(func() {
			if stop() || r == nil {
				return
			}
			t.reading = false
			a.applyJSONL(t, r)
			a.invalidate()
		})
	})
}

// jsonlRead is what a read of a table found.
type jsonlRead struct {
	ix     *jsonlIndex
	want   jsonlWant
	view   []int32
	keys   []jsonlSortKey
	keysOf string
}

// readJSONL indexes text, unless ix has it, and finds the rows want
// shows, where of want.where, nil once stop says to; had has the sort keys
// found last.
func readJSONL(text string, ix *jsonlIndex, had *jsonlRead, want jsonlWant, where []jsonlWhere, stop func() bool) *jsonlRead {
	if ix == nil {
		ix = indexJSONL(text)
	}
	r := &jsonlRead{ix: ix, want: want}
	var filter []int32
	if want.query != "" {
		if filter = filterRows(ix, want.query, stop); filter == nil {
			return nil
		}
	}
	if len(where) > 0 {
		if filter = filterWhere(ix, filter, want.query == "", where, stop); filter == nil {
			return nil
		}
	}
	if want.sort != "" {
		if had.ix == ix && had.keysOf == want.sort {
			r.keys = had.keys
		} else if col, ok := pathOfID(want.sort); ok {
			if r.keys = sortKeys(ix, col, stop); r.keys == nil {
				return nil
			}
		}
		r.keysOf = want.sort
	}
	r.view = jsonlView(ix, filter, want.query != "" || len(where) > 0, r.keys, want.desc)
	return r
}

// pathOfID returns the column of an ID pathID made.
func pathOfID(id string) (*jsonlColumn, bool) {
	if id == pathID(nil) {
		return newColumn(nil, ""), true
	}
	var path []jsonlStep
	for len(id) > 0 {
		mark := id[0]
		id = id[1:]
		end := strings.IndexAny(id, "\x01\x02")
		if end < 0 {
			end = len(id)
		}
		part := id[:end]
		id = id[end:]
		switch mark {
		case '\x01':
			n, err := strconv.Atoi(part)
			if err != nil {
				return nil, false
			}
			path = append(path, jsonlStep{index: n, item: true})
		case '\x02':
			path = append(path, jsonlStep{key: part})
		default:
			return nil, false
		}
	}
	return newColumn(path, ""), len(path) > 0
}

// applyJSONL shows what a read found, keeping the row chosen.
func (a *app) applyJSONL(t *jsonlTable, r *jsonlRead) {
	chosen := int32(-1)
	if t.ix != nil && t.row >= 0 && t.row < t.count() {
		chosen = t.rowAt(t.row)
	}
	sameText := t.ix != nil && r.ix == t.ix
	t.ix, t.shown, t.view = r.ix, r.want, r.view
	t.keys, t.keysOf, t.keysIx = r.keys, r.keysOf, r.ix
	if !sameText {
		t.cols = jsonlColumns(r.ix, t.cols)
		t.cells, t.cellsOf = nil, nil
		if chosen >= int32(r.ix.rows()) {
			chosen = -1
		}
	}
	t.row = -1
	if chosen >= 0 {
		t.row = t.indexOfRow(chosen)
	}
	if t.line >= 0 && !r.ix.partial {
		row := int32(min(r.ix.rowOfLine(t.line), r.ix.rows()-1))
		t.line = -1
		if i := t.indexOfRow(row); i >= 0 {
			t.row = i
			t.list.ScrollTo(i, style.Start)
		}
	}
	if t.row < 0 && t.count() > 0 {
		t.row = 0
	}
	t.chosen.Clear()
	if t.row >= 0 {
		t.chosen.Add(int(t.rowAt(t.row)))
	}
}

// rowCells returns the cells of a row for cols.
func (t *jsonlTable) rowCells(row int32, cols []*jsonlColumn) []jsonlCell {
	if !slices.Equal(cols, t.cellsOf) || len(t.cells) > 4096 {
		t.cells, t.cellsOf = map[int32][]jsonlCell{}, cols
	}
	if got, ok := t.cells[row]; ok {
		return got
	}
	line := t.ix.line(int(row))
	out := make([]jsonlCell, len(cols))
	if t.ix.kinds[row] == jsonlInvalid {
		if len(out) > 0 {
			out[0] = jsonlCell{cellLine(line, jsonlCellMax), cellInvalid}
		}
	} else {
		for k, col := range cols {
			if raw, ok := lookup(line, col.path); ok && raw != "" {
				out[k] = cellOf(raw)
			}
		}
	}
	t.cells[row] = out
	return out
}

// measureColumn gives a column the width of its title and the cells of
// the first rows, and says whether it holds numbers.
func (t *jsonlTable) measureColumn(col *jsonlColumn, size float32) {
	if t.widths == nil {
		t.widths, t.ends = map[string]float32{}, map[string]bool{}
	}
	if _, ok := t.widths[col.id]; ok {
		return
	}
	chars, numbers, values := len([]rune(col.title()))+2, 0, 0
	for i := range min(t.ix.rows(), 100) {
		if t.ix.kinds[i] == jsonlInvalid {
			continue
		}
		raw, ok := lookup(t.ix.line(i), col.path)
		if !ok || raw == "" {
			continue
		}
		cell := cellOf(raw)
		chars = max(chars, len([]rune(cell.text)))
		values++
		if cell.kind == cellNumber {
			numbers++
		}
	}
	t.widths[col.id] = clamp(float32(chars)*size*0.6+20, 56, 320)
	t.ends[col.id] = values > 0 && numbers*2 > values
}

// jsonlView shows a table of the rows of a file of JSON Lines.
func (a *app) jsonlView(v *viewer, name string) {
	c := ui.Current()
	t := v.jsonl
	copiedAt := ui.NewSignal(t.copied)
	ui.Watch(a.uiChanges, func(_, _ uint64) {
		a.followJSONL(v)
		if t.wash.fresh {
			t.wash.at, t.wash.fresh = c.Now(), false
			if t.wash.id == "" {
				t.copied = t.wash.at
				copiedAt.Set(t.copied)
			}
		}
	})
	ui.Watch(copiedAt.Get, func(at, _ time.Time) {
		if left := jsonlCopiedFor - c.Now().Sub(at); !at.IsZero() && left > 0 {
			cancel := c.After(left, a.changed)
			ui.OnCleanup(cancel)
		}
	})
	readAt := func() time.Time {
		a.uiChanges()
		if t.reading {
			return t.readingAt
		}
		return time.Time{}
	}
	ui.Watch(readAt, func(when, _ time.Time) {
		if !when.IsZero() {
			cancel := c.After(max(0, readingShows-time.Since(when)), a.changed)
			ui.OnCleanup(cancel)
		}
	})
	ui.Column().Key("jsonl").Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }),
	).Children(func() {
		a.jsonlBar(v)
		ui.Divider()
		ui.Show(func() bool { a.uiChanges(); return t.ix != nil && t.ix.rows() == 0 }, func() {
			a.viewEmpty("file-text", locales.JsonlEmpty())
		})
		ui.Show(func() bool {
			a.uiChanges()
			return t.ix != nil && t.ix.rows() != 0 && t.count() == 0 && t.filtered()
		}, func() {
			ui.Dynamic(func() { a.uiChanges(); a.jsonlNoMatch(t) })
		})
		ui.Show(func() bool { a.uiChanges(); return t.count() > 0 }, func() {
			grid := func() {
				type gridKey struct {
					index    *jsonlIndex
					contents jsonlWant
					columns  string
				}
				ui.For(func() []gridKey {
					a.uiChanges()
					var ids strings.Builder
					for _, col := range t.shownColumns() {
						ids.WriteString(col.id)
						ids.WriteByte(0)
					}
					return []gridKey{{t.ix, t.shown, ids.String()}}
				}, func(key gridKey) gridKey { return key }, func(_ gridKey) {
					a.jsonlGrid(v, name)
				})
			}
			ui.Show(func() bool { a.uiChanges(); return t.details }, func() {
				ui.SplitVerticalPercent(t.split, grid, func() { a.jsonlDetails(v) }).Key("jsonl-split").Style(style.Grow(1))
			}, grid)
		})
	})
}

func (t *jsonlTable) focusFind() {
	if t.filter == nil || !t.filter.Valid() {
		t.wantFind = true
		return
	}
	t.input.Focus()
	t.filter.SetTextSelection(0, utf8.RuneCountInString(t.query))
}

// filtered reports whether the rows shown are filtered, by a query or by
// values.
func (t *jsonlTable) filtered() bool { return t.shown.query != "" || t.shown.where != "" }

// clearFilters shows every row again.
func (t *jsonlTable) clearFilters() {
	t.query, t.where = "", nil
	if t.filterText != nil {
		t.filterText.Set("")
	}
}

// addWhere filters the rows by a column's value raw: to those that hold
// it, or, when not, to those that don't. It takes the place of a filter it
// makes needless: any other of the column, for one that keeps a value.
func (t *jsonlTable) addWhere(col *jsonlColumn, raw string, not bool) {
	cell := cellOf(raw)
	w := jsonlWhere{id: col.id, value: valueKey(raw), not: not, title: col.title(), text: cellLine(cell.text, 40), kind: cell.kind}
	t.where = slices.DeleteFunc(t.where, func(o jsonlWhere) bool {
		return o.id == w.id && (!o.not || !not || o.value == w.value)
	})
	t.where = append(t.where, w)
}

// jsonlNoMatch says no row is left by the filters, and offers to clear
// them.
func (a *app) jsonlNoMatch(t *jsonlTable) {
	text := locales.JsonlNoMatch(t.shown.query)
	if t.shown.where != "" {
		text = locales.JsonlNoMatchFilters()
	}
	ui.Column().Key("jsonl-none").Style(style.Width(style.Fill), style.Align(style.Center)).Children(func() {
		a.viewEmpty("search", text)
		a.barButton("jsonl-clear", locales.JsonlClearFilters()).OnClick(func() {
			t.clearFilters()
			a.post(func() { a.focusColumn() })
		})
	})
}

// whereChip is a filter by a value, with a button to remove it.
func (a *app) whereChip(t *jsonlTable, w jsonlWhere) {
	p := a.pal
	op := "="
	if w.not {
		op = "≠"
	}
	ui.Row().Style(style.Height(22), style.Padding(0, 2, 0, 8), style.Gap(4), style.Radius(11), style.Align(style.Center), style.Shrink(1), wordIn,
		style.Background(func() style.Color { a.uiChanges(); return a.pal.text.Alpha(0.07) }),
	).Tooltip(w.title + " " + op + " " + w.text).Children(func() {
		ui.Text(w.title).Style(style.FontSize(12), style.TextColor(p.muted), style.SingleLine(true), style.NoShrink(true))
		ui.Text(op).Style(style.FontSize(12), style.TextColor(p.faint), style.NoShrink(true))
		ui.Text(w.text).Style(style.FontSize(12), style.Font(a.font.family), style.TextColor(a.cellColor(w.kind)), style.SingleLine(true), style.Shrink(1))
		button := a.jsonlTool("remove", locales.JsonlRemoveFilter(), iconX(), 18, 10, p.muted)
		button.OnClick(func() {
			t.where = slices.DeleteFunc(t.where, func(other jsonlWhere) bool { return other == w })
			a.changed()
		})
	})
}

func (a *app) jsonlTool(key, label string, icon *ui.SVG, width, size float32, color style.Color) ui.Element {
	b := ui.ButtonBase().Key(key).Style(
		style.Width(width), style.Height(22), style.Radius(4), style.Align(style.Center), style.Justify(style.Center), style.NoShrink(true),
		style.Dynamic(func() style.Attr { a.uiChanges(); return style.Hover(style.Background(a.pal.hover)) }), hoverFade,
	).Label(label).Tooltip(label)
	pressPose(b)
	return b.Children(func() { ui.Icon(icon).Style(style.FontSize(size), style.TextColor(color)) })
}

// jsonlBar is the bar over a table: its filter and what it shows.
func (a *app) jsonlBar(v *viewer) {
	t := v.jsonl
	ui.Row().Key("jsonl-bar").Style(style.Padding(6, 10), style.Gap(10), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.Box().Key("jsonl-filter").Style(style.Width(260), style.Shrink(1)).Children(func() {
			value := ui.NewSignal(t.query)
			t.filterText = value
			a.mediaField(func() bool { return t.input.Focused() }, 4).Children(func() {
				in := ui.TextInputBase(value).Placeholder(locales.JsonlFilter())
				t.filter = in
				a.textKeys(in.Element).Ref(&t.input).Key("jsonl-query").Label(locales.JsonlFilter()).Style(style.Grow(1), style.MinWidth(0), style.FontSize(12.5))
				if t.wantFind {
					t.wantFind = false
					in.AutoFocus()
					in.SetTextSelection(0, utf8.RuneCountInString(t.query))
				}
				in.OnChange(func() { t.query = value.Peek(); a.changed() }).
					OnSubmit(v.focus).OnTextKey(func(k ui.TextKey) bool {
					if k.Key != ui.KeyEscape {
						return false
					}
					if t.query != "" || len(t.where) > 0 {
						t.clearFilters()
						a.changed()
					} else {
						v.focus()
					}
					return true
				})
				ui.OnCleanup(func() {
					if t.filter == in {
						t.filter, t.filterText = nil, nil
					}
				})
			})
		})
		ui.For(func() []jsonlWhere { a.uiChanges(); return t.where }, func(w jsonlWhere) jsonlWhere { return w }, func(w jsonlWhere) {
			a.whereChip(t, w)
		})
		ui.Text(func() string {
			a.uiChanges()
			switch {
			case t.ix != nil && t.ix.partial || t.reading && time.Since(t.readingAt) >= readingShows:
				return locales.JsonlReading()
			case t.ix == nil:
				return ""
			case t.filtered():
				return locales.JsonlRowsOf(t.count(), t.ix.rows())
			default:
				return locales.JsonlRows(t.ix.rows())
			}
		}).Key("jsonl-count").Style(style.FontSize(12), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }),
			style.FontFeatures("tnum"), style.SingleLine(true), style.NoShrink(true), slideAlong,
		)
		ui.Spacer()
		hidden := func() int { a.uiChanges(); return len(t.hiddenColumns()) }
		ui.Show(func() bool { return hidden() > 0 }, func() {
			label := func() string { return locales.JsonlHiddenColumns(hidden()) }
			ui.ButtonBase().Key("jsonl-hidden").Style(style.Height(22), style.Padding(0, 6), style.Radius(4), style.Align(style.Center),
				style.Dynamic(func() style.Attr { a.uiChanges(); return style.Hover(style.Background(a.pal.hover)) }), hoverFade,
			).Label(label).Tooltip(locales.JsonlShowColumn()).Menu(func(m *ui.Menu) { a.jsonlShowMenu(m, t) }).Children(func() {
				ui.Text(label).Style(style.FontSize(12), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.FontFeatures("tnum"))
			})
		})
		label := locales.JsonlDetails()
		b := a.jsonlTool("jsonl-details", label, iconBraces(), 26, 13, a.pal.muted)
		b.Selected(func() bool { a.uiChanges(); return t.details }).OnClick(func() { t.details = !t.details; a.changed() })
	})
}

// jsonlShowMenu lists the hidden columns of a table, to show again.
func (a *app) jsonlShowMenu(m *ui.Menu, t *jsonlTable) {
	hidden := t.hiddenColumns()
	if len(hidden) > 1 {
		m.Item(locales.JsonlShowAll()).OnClick(func() {
			for _, col := range hidden {
				col.hidden = false
			}
			a.changed()
		})
		m.Separator()
	}
	for _, col := range hidden[:min(len(hidden), 100)] {
		m.Item(col.title()).OnClick(func() { col.hidden = false; a.changed() })
	}
}

// jsonlGrid is the table of the rows, keyed by original source line.
func (a *app) jsonlGrid(v *viewer, name string) {
	t := v.jsonl
	const size = 12.5
	shown := t.shownColumns()
	lastLine := 1
	if n := t.ix.rows(); n > 0 {
		lastLine = int(t.ix.lines[n-1]) + 1
	}
	cols := []ui.TableColumn{{Title: "#", ID: "#", Width: float32(len(strconv.Itoa(lastLine)))*size*0.6 + 22,
		Align: style.End, Fixed: true, RowHeader: true}}
	for _, col := range shown {
		t.measureColumn(col, size)
		align := style.Start
		if t.ends[col.id] {
			align = style.End
		}
		cols = append(cols, ui.TableColumn{Title: col.title(), ID: col.id, Width: t.widths[col.id], MinWidth: 40,
			Align: align, Sortable: true})
	}
	rowKey := func() int {
		if t.row < 0 || t.row >= t.count() {
			return -1
		}
		return int(t.rowAt(t.row))
	}
	rowPick, order, cells := ui.NewSignal(rowKey()), ui.NewSignal(t.sort), ui.NewSignal(t.list.Cells)
	query := foldASCII(t.shown.query)
	mono := style.Of(style.FontSize(size), style.Font(func() string { a.uiChanges(); return a.font.family }), style.FontFeatures("tnum"), style.SingleLine(true))
	ix, view := t.ix, t.view
	rowAt := func(i int) int {
		if view != nil {
			return int(view[i])
		}
		return i
	}
	const rowHeight = 32
	ui.Box().Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0)).Children(func() {
		var table *ui.TableElement[int, int]
		table = ui.Table(t.list.items(t.count(), rowAt), func(i int) int { return i }, cols, func(key, j int) {
			row := int32(key)
			id := "#"
			if j > 0 {
				id = shown[j-1].id
			}
			a.copyWash(t, row, id)
			selected := func() bool { return table != nil && table.CellSelected(key, j) }
			if j == 0 {
				ui.Text(strconv.Itoa(int(ix.lines[row])+1)).Style(mono, style.Dynamic(func() style.Attr {
					a.uiChanges()
					if selected() {
						return style.Of()
					}
					switch {
					case ix.kinds[row] == jsonlInvalid:
						return style.TextColor(a.pal.dangerFg)
					case rowPick.Get() == key:
						return style.TextColor(a.pal.gutterNow)
					default:
						return style.TextColor(a.pal.gutter)
					}
				}))
				return
			}
			cell := t.rowCells(row, shown)[j-1]
			if cell.kind == cellMissing {
				return
			}
			ui.Spans(func() []ui.Span {
				a.uiChanges()
				if selected() {
					return []ui.Span{{Text: cell.text}}
				}
				spans := []ui.Span{{Text: cell.text, Style: style.TextColor(a.cellColor(cell.kind))}}
				for _, h := range foldHits(cell.text, query, jsonlHitsMax) {
					spans = markSpans(spans, h[0], h[1], a.pal.match)
				}
				return spans
			}).Style(mono)
		}).Style(style.Grow(1)).Label(locales.PreviewLabel(name)).RowHeight(rowHeight).
			Select(rowPick).SelectMany(t.chosen).CellSelect(cells).Sort(order).
			MenuKeepsSelection().VirtualColumns().
			HeaderMenu(func(m *ui.Menu, j int) {
				if j > 0 && j-1 < len(shown) {
					a.jsonlColumnMenu(m, v, shown[j-1])
				} else {
					a.jsonlShowMenu(m, t)
				}
			}).CellMenu(func(m *ui.Menu, key, j int) { a.jsonlCellMenu(m, v, int32(key), shown, j) }).
			OnActivate(func(key int) { a.jsonlToSource(v, int32(key)); a.changed() })
		table.Element.Key("jsonl-table")
		table.Columns(t.list.columns)
		v.retainPane(table.Rows.Element)
		ui.OnCleanup(func() {
			if table.Rows.Focused() && a.activeViewer() == v {
				v.focusNext = true
			}
		})
		t.list.bind(table.Rows, rowHeight, nil)
		ui.Watch(rowPick.Get, func(key, _ int) {
			if i := t.indexOfRow(int32(key)); i != t.row {
				t.row = i
				a.changed()
			}
		})
		ui.Watch(cells.Get, func(r, _ ui.ColumnRange) {
			if t.list.Cells != r {
				t.list.Cells = r
				a.changed()
			}
		})
		ui.Watch(order.Get, func(sort, _ ui.SortOrder) {
			if t.sort != sort {
				t.sort = sort
				a.changed()
			}
		})
		ui.Watch(a.uiChanges, func(_, _ uint64) {
			rowPick.Set(rowKey())
			cells.Set(t.list.Cells)
			order.Set(t.sort)
		})
		a.takeMediaKeys(table.Rows.Element, func(ev ui.InputEvent) bool { return a.jsonlInput(v, ev) })
	})
}

func (a *app) jsonlCellMenu(m *ui.Menu, v *viewer, row int32, shown []*jsonlColumn, j int) {
	t := v.jsonl
	if j > 0 && j-1 < len(shown) {
		col := shown[j-1]
		m.Item(locales.JsonlCopyValue()).OnClick(func() { a.copyJSONLValue(t, row, col) })
	}
	m.Item(locales.JsonlCopyLine()).OnClick(func() { a.copyJSONLLine(t, row) })
	if j > 0 && j-1 < len(shown) && t.ix.kinds[row] != jsonlInvalid {
		col := shown[j-1]
		if raw, ok := lookup(t.ix.line(int(row)), col.path); ok && raw != "" {
			m.Separator()
			m.Item(locales.JsonlFilterValue()).OnClick(func() { t.addWhere(col, raw, false); a.changed() })
			m.Item(locales.JsonlHideValue()).OnClick(func() { t.addWhere(col, raw, true); a.changed() })
		}
	}
	m.Separator()
	m.Item(a.withKey(locales.JsonlShowInSource(), "view.togglePreview")).OnClick(func() { a.jsonlToSource(v, row); a.changed() })
}

// cellColor is the color of a cell of kind, as the editor colors JSON.
func (a *app) cellColor(kind byte) style.Color {
	p := a.pal
	switch kind {
	case cellNumber:
		return p.syntax[highlight.Number]
	case cellBool, cellNull:
		return p.syntax[highlight.Constant]
	case cellObject, cellArray:
		return p.muted
	case cellInvalid:
		return p.dangerFg
	}
	return p.text
}

// jsonlColumnMenu is the menu of a column's header.
func (a *app) jsonlColumnMenu(m *ui.Menu, v *viewer, col *jsonlColumn) {
	t := v.jsonl
	setSort := func(order ui.SortOrder) { t.sort = order; a.changed() }
	m.Item(locales.JsonlSortAscending()).OnClick(func() { setSort(ui.SortOrder{Column: col.id}) })
	m.Item(locales.JsonlSortDescending()).OnClick(func() { setSort(ui.SortOrder{Column: col.id, Descending: true}) })
	if t.sort.Column != "" {
		m.Item(locales.JsonlSortNone()).OnClick(func() { setSort(ui.SortOrder{}) })
	}
	m.Separator()
	if t.canExpand(col) {
		m.Item(locales.JsonlExpand()).OnClick(func() { a.expandJSONL(v, col); a.changed() })
	}
	if parent := t.column(col.parent); col.parent != "" && parent != nil {
		m.Item(locales.JsonlCollapse(parent.title())).OnClick(func() { t.collapse(parent); a.changed() })
	}
	if len(t.shownColumns()) > 1 {
		m.Item(locales.JsonlHide()).OnClick(func() {
			col.hidden = true
			if t.sort.Column == col.id {
				t.sort = ui.SortOrder{}
			}
			a.changed()
		})
	}
	if len(t.hiddenColumns()) > 0 {
		m.Submenu(locales.JsonlShowColumn(), func(m *ui.Menu) { a.jsonlShowMenu(m, t) })
	}
}

// canExpand reports whether a column holds objects or arrays in the first
// rows, whose members can be columns.
func (t *jsonlTable) canExpand(col *jsonlColumn) bool {
	if t.expanding[col.id] {
		return false
	}
	for i := range min(t.ix.rows(), 200) {
		if t.ix.kinds[i] == jsonlInvalid {
			continue
		}
		if raw, ok := lookup(t.ix.line(i), col.path); ok && raw != "" && (raw[0] == '{' || raw[0] == '[') {
			return true
		}
	}
	return false
}

// expandJSONL shows a column of objects or arrays as the columns of their
// members, found in the background, in its place.
func (a *app) expandJSONL(v *viewer, col *jsonlColumn) {
	t, ix := v.jsonl, v.jsonl.ix
	if t.expanding == nil {
		t.expanding = map[string]bool{}
	}
	t.expanding[col.id] = true
	gen := t.gen.Load()
	bg.Go(func() {
		defer recoverCrash()
		found := members(ix, col, func() bool { return false })
		a.post(func() {
			delete(t.expanding, col.id)
			if t.ix != ix || gen != t.gen.Load() && t.reading || len(found) == 0 {
				return
			}
			at := slices.Index(t.cols, col)
			if at < 0 {
				return
			}
			var add []*jsonlColumn
			for _, m := range found {
				if t.column(m.id) == nil {
					add = append(add, m)
				} else {
					t.column(m.id).hidden = false
				}
			}
			t.cols = slices.Insert(t.cols, at+1, add...)
			col.expanded = true
			if t.sort.Column == col.id {
				t.sort = ui.SortOrder{}
			}
			a.invalidate()
		})
	})
}

// collapse shows an expanded column again in place of its members.
func (t *jsonlTable) collapse(col *jsonlColumn) {
	col.expanded = false
	gone := map[string]bool{col.id: false}
	t.cols = slices.DeleteFunc(t.cols, func(m *jsonlColumn) bool {
		if _, ok := gone[m.parent]; ok && m.parent != "" {
			gone[m.id] = true
			return true
		}
		return false
	})
	if gone[t.sort.Column] {
		t.sort = ui.SortOrder{}
	}
}

// jsonlInput takes the keys a table answers beyond those of its rows.
func (a *app) jsonlInput(v *viewer, ev ui.InputEvent) bool {
	t := v.jsonl
	switch {
	case ev.Kind == ui.InputCommand && ev.Text == "copy",
		ev.Kind == ui.InputKeyDown && ev.Mods&(ui.Super|ui.Ctrl) != 0 && ev.Key == ui.KeyC:
		if t.row < 0 || t.row >= t.count() {
			return false
		}
		row := t.rowAt(t.row)
		if col := t.column(t.list.Cells.Cursor); col != nil && !t.list.Cells.All {
			a.copyJSONLValue(t, row, col)
		} else {
			a.copyJSONLLine(t, row)
		}
		return true
	case ev.Kind == ui.InputKeyDown && ev.Key == ui.KeySpace && ev.Mods == 0:
		t.details = !t.details
		return true
	case ev.Kind == ui.InputKeyDown && ev.Key == ui.KeyEscape && (t.query != "" || len(t.where) > 0):
		t.clearFilters()
		return true
	}
	return false
}

// copyJSONLValue copies the value of a row's cell: a string's text, or the
// value as JSON.
func (a *app) copyJSONLValue(t *jsonlTable, row int32, col *jsonlColumn) {
	raw, ok := lookup(t.ix.line(int(row)), col.path)
	if !ok || t.ix.kinds[row] == jsonlInvalid {
		return
	}
	if raw != "" && raw[0] == '"' {
		raw = unquote(raw)
	}
	a.services.Clipboard().SetText(raw)
	t.wash = jsonlWash{row: row, id: col.id, fresh: true}
	a.invalidate()
}

// copyJSONLLine copies a row's line whole, which its cells and the
// details' Copy button show.
func (a *app) copyJSONLLine(t *jsonlTable, row int32) {
	a.services.Clipboard().SetText(t.ix.line(int(row)))
	t.wash = jsonlWash{row: row, fresh: true}
	a.invalidate()
}

// copyWash washes a cell of row in the column of id over for a moment once
// it was copied, the wash fading over motionEnter: what ⌘C took shows
// without a word.
func (a *app) copyWash(t *jsonlTable, row int32, id string) {
	box := ui.Box().Key("copied").Style(style.Position(style.Absolute), style.Left(0), style.Right(0), style.Top(0), style.Bottom(0)).PassThrough(true)
	ui.Watch(func() time.Time {
		a.uiChanges()
		w := t.wash
		if w.row == row && (w.id == "" || w.id == id) {
			return w.at
		}
		return time.Time{}
	}, func(_, _ time.Time) { box.Repaint() })
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		w := t.wash
		since := pt.Now().Sub(w.at)
		if w.at.IsZero() || w.row != row || w.id != "" && w.id != id || since < 0 || since >= motionEnter {
			return
		}
		k := 1 - ui.EaseOut(float32(since)/float32(motionEnter))
		pt.Fill(r, a.pal.text.Alpha(0.16*k), 0)
		pt.RepaintNext()
	})
}

func (a *app) jsonlDetails(v *viewer) {
	c := ui.Current()
	t := v.jsonl
	row := func() int32 {
		a.uiChanges()
		if t.row < 0 || t.row >= t.count() {
			return -1
		}
		return t.rowAt(t.row)
	}
	type detailKey struct {
		index   *jsonlIndex
		row     int32
		field   string
		version uint64
		query   string
		palette *palette
	}
	key := ui.NewMemo(func() detailKey {
		r := row()
		field := ""
		if r >= 0 && t.ix.kinds[r] != jsonlInvalid && !t.list.Cells.All {
			if col := t.column(t.list.Cells.Cursor); col != nil && len(col.path) > 0 {
				field = col.id
			}
		}
		return detailKey{t.ix, r, field, t.shown.version, t.shown.query, a.pal}
	})
	ui.Column().Key("jsonl-details-pane").Style(style.Width(style.Fill), style.Height(style.Fill), style.MinHeight(0),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }),
	).Children(func() {
		ui.Show(func() bool { return row() >= 0 }, func() {
			ui.Row().Key("jsonl-details-bar").Style(style.Padding(4, 10), style.Gap(6), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				ui.Text(func() string {
					k := key.Get()
					if k.row < 0 {
						return ""
					}
					return locales.JsonlLine(int(k.index.lines[k.row]) + 1)
				}).Style(style.FontSize(12), style.FontWeight(600), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.FontFeatures("tnum"), style.NoShrink(true))
				ui.Show(func() bool { return key.Get().field != "" }, func() {
					ui.Icon(iconChevronRight()).Style(style.FontSize(11), style.TextColor(a.pal.faint), style.NoShrink(true))
					ui.Text(func() string {
						if col := t.column(key.Get().field); col != nil {
							return col.title()
						}
						return ""
					}).Key("jsonl-field").Style(style.FontSize(12), style.Font(a.font.family), style.TextColor(a.pal.text), style.SingleLine(true), style.Shrink(1))
				})
				ui.Spacer()
				copyLine := func() {
					if r := row(); r >= 0 {
						a.copyJSONLLine(t, r)
					}
				}
				ui.Show(func() bool {
					a.uiChanges()
					return !t.copied.IsZero() && c.Now().Sub(t.copied) < jsonlCopiedFor
				}, func() {
					a.jsonlTool("jsonl-copy", locales.JsonlCopied(), iconCheck(), 24, 13, a.pal.addedFg).OnClick(copyLine)
				}, func() {
					a.jsonlTool("jsonl-copy", locales.JsonlCopyLine(), iconCopy(), 24, 13, a.pal.muted).OnClick(copyLine)
				})
				source := a.withKey(locales.JsonlShowInSource(), "view.togglePreview")
				a.jsonlTool("jsonl-source", source, iconFileCode(), 24, 13, a.pal.muted).OnClick(func() {
					a.jsonlToSource(v, row())
					a.changed()
				})
			})
			sc := ui.ScrollView().Key("jsonl-pretty").TrackScroll(t.prettyScroll).Style(style.Grow(1), style.MinHeight(0), style.Padding(prettyPad, 10, 12, 10))
			pretty := ui.NewMemoFunc(func() []ui.Span {
				k := key.Get()
				if k.row < 0 {
					return nil
				}
				var path []jsonlStep
				if field := t.column(k.field); field != nil {
					path = field.path
				}
				line := k.index.line(int(k.row))
				t.pretty, t.prettyText, t.markAt = a.prettySpans(line, k.index.kinds[k.row] == jsonlInvalid, path, k.query)
				t.prettyOf = strconv.Itoa(int(k.row)) + ":" + strconv.FormatUint(k.version, 10) + ":" + k.query + ":" + k.field
				return t.pretty
			}, nil)
			sc.Children(func() {
				ui.Spans(pretty).Key("jsonl-pretty-text").Style(style.FontSize(prettySize),
					style.Font(func() string { a.uiChanges(); return a.font.family }), style.LineHeight(prettyLineH/prettySize),
				).Selectable()
			})
			size := sc.Size()
			ui.Watch(func() detailKey {
				if size.Get().Height == 0 {
					return detailKey{row: -1}
				}
				pretty.Get()
				return key.Get()
			}, func(k, _ detailKey) {
				if k.row >= 0 {
					t.revealField(sc, k.row, k.field)
				}
			})
		}, func() {
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
				ui.Text(locales.JsonlNoRow()).Style(style.FontSize(12), style.TextColor(a.pal.muted))
			})
		})
	})
}

// prettySpans are a row's line indented and colored as the editor colors
// JSON, or, for a line that is not JSON, why and the line; the member at
// path and the matches of query marked. It returns their text too, and
// where the member at path starts in it, -1 for none.
func (a *app) prettySpans(line string, invalid bool, path []jsonlStep, query string) ([]ui.Span, string, int) {
	p := a.pal
	if invalid {
		why := locales.JsonlNotJSON(jsonlError(line)) + "\n\n"
		return []ui.Span{
			{Text: why, Style: style.TextColor(p.dangerFg)},
			{Text: line, Style: style.TextColor(p.text)},
		}, why + line, -1
	}
	text := prettyJSON(line)
	more := false
	if len(text) > jsonlPrettyMax {
		cut := strings.LastIndexByte(text[:jsonlPrettyMax], '\n')
		text, more = text[:max(cut, 0)], true
	}
	var spans []ui.Span
	var last style.Color
	add := func(s string, col style.Color) {
		if n := len(spans); n > 0 && last == col {
			spans[n-1].Text += s
			return
		}
		spans = append(spans, ui.Span{Text: s, Style: style.TextColor(col)})
		last = col
	}
	for i := 0; i < len(text); {
		ch := text[i]
		switch {
		case ch == '"':
			e := skipString(text, i)
			col := p.syntax[highlight.String]
			if k := skipSpace(text, e); k < len(text) && text[k] == ':' {
				col = p.syntax[highlight.Attribute]
			}
			add(text[i:e], col)
			i = e
		case ch == '-' || isDigit(ch):
			e := skipValue(text, i)
			add(text[i:e], p.syntax[highlight.Number])
			i = e
		case ch == 't' || ch == 'f' || ch == 'n':
			e := skipValue(text, i)
			add(text[i:e], p.syntax[highlight.Constant])
			i = e
		default:
			e := i + 1
			for e < len(text) && !strings.ContainsRune("\"-0123456789tfn", rune(text[e])) {
				e++
			}
			add(text[i:e], p.muted)
			i = e
		}
	}
	if more {
		add("\n…", p.muted)
	}
	// Past the text, "…" is never marked.
	at := -1
	if from, to, ok := lookupAt(text, path); ok {
		spans, at = markSpans(spans, from, to, p.word), from
	}
	for _, h := range foldHits(text, foldASCII(query), jsonlHitsMax) {
		spans = markSpans(spans, h[0], h[1], p.match)
	}
	return spans, text, at
}

// prettyLineH is the height of a line of the details' text, and
// prettyPad the room above it.
const (
	prettySize  = 12.5
	prettyLineH = prettySize * 1.45
	prettyPad   = 4
)

// prettyTop is how far down the details' text, laid out width wide, the
// line holding byte at starts: its lines counted, each as many as its
// characters wrap to, as the editor's font is monospaced.
func prettyTop(text string, at int, width float32) float32 {
	perLine := max(int(width/(prettySize*0.6)), 1)
	lines := 0
	for rest := text[:at]; ; {
		nl := strings.IndexByte(rest, '\n')
		if nl < 0 {
			break
		}
		lines += 1 + (utf8.RuneCountInString(rest[:nl])-1)/perLine
		rest = rest[nl+1:]
	}
	return prettyPad + float32(lines)*prettyLineH
}

// revealField scrolls the details of row to the member of the chosen
// field, as little as shows it, and to their top for another row: at once
// as the keys move along the rows, gliding over motionMove to another
// field of the row when it is near.
func (t *jsonlTable) revealField(sc ui.Element, row int32, field string) {
	reveal := strconv.Itoa(int(row)) + ":" + field
	if t.revealed == reveal {
		return
	}
	sameRow := strings.HasPrefix(t.revealed, strconv.Itoa(int(row))+":")
	t.revealed = reveal
	s := t.prettyScroll
	view := sc.Bounds()
	top := s.Y()
	switch {
	case t.markAt >= 0 && view.H > 0:
		y := prettyTop(t.prettyText, t.markAt, view.W-20)
		if y < s.Y() || y+prettyLineH > s.Y()+view.H {
			top = max(0, y-view.H/3)
		}
	case !sameRow:
		top = 0
	}
	if top == s.Y() && !s.Scrolling() {
		return
	}
	glide := ui.Animation{}
	if d := top - s.Y(); sameRow && max(d, -d) < 3*view.H {
		glide = ui.Animation{Duration: motionMove, Ease: ui.EaseOut}
	}
	if glide.Duration == 0 {
		s.ScrollTo(s.X(), top)
	} else {
		s.ScrollTo(s.X(), top, glide)
	}
}

// jsonlToSource shows a table's text in its place, at the line of row.
func (a *app) jsonlToSource(v *viewer, row int32) {
	d := a.activeEditor()
	if d == nil || d.preview != v {
		return
	}
	t := v.jsonl
	if i := t.indexOfRow(row); i >= 0 {
		t.row = i
	}
	a.setPreview(d, false)
	a.focusColumn()
}

// jsonlModeButtons choose how a file of JSON Lines shows: its source or
// its table, the one it shows marked.
func (a *app) jsonlModeButtons(t *colTab, d *editor) {
	ui.Row().Key("jsonl-modes").Style(style.Height(crumbsH-4), style.Padding(1), style.Gap(1), style.Radius(5), style.Align(style.Center), style.NoShrink(true),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.hover.Alpha(0.5) }),
	).Label(locales.JsonlModes()).Children(func() {
		for _, m := range []struct {
			table bool
			label string
			icon  *ui.SVG
		}{{false, locales.MarkdownModeSource(), iconFileCode()}, {true, locales.JsonlModeTable(), iconRows()}} {
			on := func() bool { a.uiChanges(); return (d.preview != nil) == m.table }
			label := a.withKey(m.label, "view.togglePreview")
			b := ui.ButtonBase().Key(m.table).Style(style.Height(crumbsH-6), style.Padding(0, 6), style.Radius(4), style.Align(style.Center), hoverFade,
				style.Dynamic(func() style.Attr { a.uiChanges(); return style.Hover(style.Background(a.pal.hover)) }),
				style.Dynamic(func() style.Attr {
					if on() {
						return style.Background(a.pal.editor)
					}
					return style.Of()
				}),
			).Label(label).Tooltip(label).Selected(on)
			pressPose(b)
			b.Children(func() {
				ui.Icon(m.icon).Style(style.FontSize(13), style.TextColor(func() style.Color {
					if on() {
						return a.pal.text
					}
					return a.pal.muted
				}))
			})
			b.OnClick(func() {
				if !on() {
					if col, i := a.locate(t); col != nil {
						a.activate(col, i, true)
					}
					a.setPreview(d, m.table)
					a.focusColumn()
					a.changed()
				}
			})
		}
	})
}

// setJSONLOpen has files of JSON Lines open as their table or source.
func (a *app) setJSONLOpen(mode string) {
	a.setPref("jsonlMode", func(p *settings.Prefs) { p.JSONLMode = mode })
}

// jsonlStatus is the status bar's part for a table: the lines that are
// not JSON, which a click goes through, and its columns.
func (a *app) jsonlStatus(v *viewer, item func(key, label, tip string, icon *ui.SVG, fn func())) {
	t := v.jsonl
	if t.ix == nil || t.ix.rows() == 0 {
		return
	}
	if n := t.ix.invalid; n > 0 {
		item("jsonl-invalid", locales.JsonlInvalid(n), locales.JsonlNextInvalid(), iconTriangleAlert(), func() { a.nextInvalidJSONL(v) })
	}
	item("jsonl-columns", locales.JsonlColumns(len(t.shownColumns())), "", nil, nil)
}

// nextInvalidJSONL chooses the next row shown after the chosen one that
// is not JSON, from the top past the last.
func (a *app) nextInvalidJSONL(v *viewer) {
	t := v.jsonl
	n := t.count()
	for k := 1; k <= n; k++ {
		i := (max(t.row, -1) + k + n) % n
		if t.ix.kinds[t.rowAt(i)] == jsonlInvalid {
			t.row = i
			t.chosen.Clear()
			t.chosen.Add(int(t.rowAt(i)))
			t.list.ScrollTo(i, 0)
			v.focus()
			a.changed()
			return
		}
	}
}

// markSpans gives the text of spans from byte from to byte to, counted
// across them all, the background bg.
func markSpans(spans []ui.Span, from, to int, bg style.Color) []ui.Span {
	if from >= to {
		return spans
	}
	out := make([]ui.Span, 0, len(spans)+2)
	at := 0
	for _, sp := range spans {
		start, end := at, at+len(sp.Text)
		at = end
		lo, hi := max(from, start)-start, min(to, end)-start
		if lo >= hi {
			out = append(out, sp)
			continue
		}
		if lo > 0 {
			head := sp
			head.Text = sp.Text[:lo]
			out = append(out, head)
		}
		mid := sp
		mid.Text, mid.Style = sp.Text[lo:hi], style.Of(sp.Style, style.TextBackground(bg))
		out = append(out, mid)
		if hi < len(sp.Text) {
			tail := sp
			tail.Text = sp.Text[hi:]
			out = append(out, tail)
		}
	}
	return out
}

// longLineView shows in place of the source of a file of JSON Lines with a
// line too long for the editor, which would lay it out whole: which line,
// and a button back to the table, which shows every row.
func (a *app) longLineView(d *editor) {
	ui.Column().Key("long-line").Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Background(a.pal.editor)).Children(func() {
		a.viewEmpty("file-text", locales.JsonlLongSource(d.longLine, d.name()))
		b := a.barButton("long-line-table", locales.JsonlShowTable()).Tooltip(a.withKey(locales.JsonlShowTable(), "view.togglePreview"))
		b.OnClick(func() {
			a.post(func() {
				a.setPreview(d, true)
				a.focusColumn()
			})
		})
	})
}
