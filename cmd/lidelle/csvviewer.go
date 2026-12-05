package main

import (
	"context"
	"errors"
	"io"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/kernel/media"
	"lidelle/internal/pagedtext"
	"lidelle/internal/remote"
	"lidelle/locales"
)

const (
	csvPageRows = 32
	csvPageMax  = 8
)

type csvRevision struct {
	path   string
	rev    uint64
	buffer bool
	paged  *pagedtext.Paged
}

type csvViewer struct {
	ctx      context.Context
	stop     context.CancelFunc
	revision csvRevision
	file     *mediaFile
	index    *media.CSV
	view     *media.CSV
	err      error

	noHeader    bool
	sort        ui.SortOrder
	applied     ui.SortOrder
	pending     ui.SortOrder
	sorting     context.CancelFunc
	restoreSort bool
	copying     context.CancelFunc
	message     string

	list     mediaList
	selected int
	pages    []csvPage
	paging   context.CancelFunc
}

type csvPage struct {
	start int
	rows  []media.CSVRow
}

type csvOpened struct {
	file  *mediaFile
	table *media.CSV
}

func isCSVPath(path string) bool {
	switch strings.ToLower(filepath.Ext(path)) {
	case ".csv", ".tsv":
		return true
	default:
		return false
	}
}

func isCSV(d *document) bool { return isCSVPath(d.path) }

func (t *csvViewer) release() {
	if t.view != nil && t.applied.Column != "" && t.applied == t.sort {
		t.restoreSort = true
	}
	t.cancelSort()
	t.cancelCopy()
	t.clearPages()
	if t.stop != nil {
		t.stop()
		t.list.trim()
	}
	t.ctx, t.stop, t.file, t.index, t.view = nil, nil, nil, nil, nil
	t.err, t.message, t.revision, t.applied = nil, "", csvRevision{}, ui.SortOrder{}
}

func (t *csvViewer) clearPages() {
	if t.paging != nil {
		t.paging()
		t.paging = nil
	}
	t.pages = nil
}

func (t *csvViewer) cancelSort() {
	if t.sorting != nil {
		t.sorting()
		t.sorting = nil
	}
}

func (t *csvViewer) cancelCopy() {
	if t.copying != nil {
		t.copying()
		t.copying = nil
	}
}

func (t *csvViewer) status() string {
	switch {
	case t.err != nil:
		return ""
	case t.index == nil:
		return locales.CsvReading()
	case t.sorting != nil:
		return locales.CsvSorting()
	}
	status := locales.JsonlRows(t.view.RowCount()) + " · " + locales.JsonlColumns(t.view.ColumnCount())
	if t.message != "" {
		status += " · " + t.message
	}
	return status
}

func (a *app) followCSV(v *viewer) {
	t, d := v.csv, v.doc
	want := csvRevision{path: d.path}
	if d.dirty() || d.encoding != nil && d.encoding.enc != nil && !d.unread() {
		want.rev, want.buffer, want.paged = d.editVersion(), true, d.paged
	}
	if t.ctx != nil && want == t.revision {
		return
	}
	t.release()
	ctx, stop := context.WithCancel(context.Background())
	t.ctx, t.revision = ctx, want
	var snap ui.TextSnapshot
	if want.buffer && want.paged == nil {
		snap = d.buf.Snapshot()
	}
	delimiter := ','
	if strings.EqualFold(filepath.Ext(want.path), ".tsv") {
		delimiter = '\t'
	}
	stopOpen := mediaTask(a, ctx, func(context.Context) (csvOpened, error) {
		// The table keeps reading this source after its indexing task ends.
		file, err := csvFile(ctx, want, snap)
		if err != nil {
			return csvOpened{}, err
		}
		table, err := media.IndexCSV(csvCancelableReader{ctx, file.reader}, file.size, delimiter)
		if err == nil {
			err = file.version()
		}
		if err != nil {
			file.release()
			return csvOpened{}, err
		}
		return csvOpened{file, table}, nil
	}, func(result csvOpened) {
		result.file.release()
	}, func(result csvOpened, err error) {
		if err != nil {
			t.err = err
			stop()
			return
		}
		if result.file.close != nil {
			// A viewport or sort can be reading the installed file. Let
			// its close finish off the UI thread after cancellation.
			context.AfterFunc(ctx, result.file.release)
		}
		t.file, t.index = result.file, result.table
		t.view = result.table.WithHeader(!t.noHeader)
		t.selected = max(0, min(t.selected, t.view.RowCount()-1))
	})
	t.stop = func() {
		stop()
		stopOpen()
	}
}

func csvFile(ctx context.Context, revision csvRevision, snap ui.TextSnapshot) (*mediaFile, error) {
	if !revision.buffer {
		return openMediaFile(revision.path, hexRemoteLimit)
	}
	if revision.paged == nil {
		if snap.ByteLen() > maxOpenBytes {
			return nil, media.ErrCSVPreviewLimit
		}
		value := snap.String()
		return &mediaFile{reader: strings.NewReader(value), size: int64(len(value))}, nil
	}
	reader, _, err := revision.paged.OpenReader(ctx)
	if err != nil {
		return nil, err
	}
	size, err := reader.Seek(0, io.SeekEnd)
	if err != nil {
		_ = reader.Close()
		return nil, err
	}
	at := &csvPagedReader{reader: reader}
	return &mediaFile{reader: at, size: size, close: at.close}, nil
}

type csvCancelableReader struct {
	ctx context.Context
	at  io.ReaderAt
}

func (r csvCancelableReader) ReadAt(p []byte, at int64) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.at.ReadAt(p, at)
}

// The paged editor exposes a stable seekable revision rather than a
// ReaderAt. Serialize the seek/read pair shared by the viewport and sorts.
type csvPagedReader struct {
	mu     sync.Mutex
	reader io.ReadSeekCloser
}

func (r *csvPagedReader) ReadAt(p []byte, at int64) (int, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.reader == nil {
		return 0, context.Canceled
	}
	if _, err := r.reader.Seek(at, io.SeekStart); err != nil {
		return 0, err
	}
	return io.ReadFull(r.reader, p)
}

func (r *csvPagedReader) close() {
	r.mu.Lock()
	defer r.mu.Unlock()
	_ = r.reader.Close()
	r.reader = nil
}

func (a *app) csvView(c *ui.Context, v *viewer) {
	t := v.csv
	a.followCSV(v)
	ui.Column(c.Key("csv-view")).Fill().Background(a.pal.editor).Children(func() {
		a.csvBar(c, v)
		ui.Divider(c)
		switch {
		case t.err != nil:
			a.viewEmpty(c, "file-text", csvError(t.err, v.doc.name()))
		case t.view == nil:
		case t.view.ColumnCount() == 0:
			a.viewEmpty(c, "file-text", locales.JsonlEmpty())
		default:
			a.followCSVSort(t)
			if !t.restoreSort {
				a.csvGrid(c, v)
			}
		}
	})
}

func csvError(err error, name string) string {
	switch {
	case errors.Is(err, media.ErrCSVPreviewLimit), errors.Is(err, remote.ErrTooLarge):
		return locales.CsvPreviewLimit()
	case errors.Is(err, media.ErrCSVSortLimit):
		return locales.CsvSortLimit()
	default:
		return locales.FailOpen(name, err.Error())
	}
}

func (a *app) csvBar(c *ui.Context, v *viewer) {
	t := v.csv
	ui.Row(c.Key("csv-bar")).FillWidth().Padding(4, 10).Gap(6).AlignItems(ui.Center).Shrink(0).Children(func() {
		header := !t.noHeader
		if ui.Checkbox(c.Key("csv-header"), &header, locales.CsvHeader()).Height(24).Changed() {
			t.noHeader = !header
			t.cancelSort()
			t.sort, t.applied = ui.SortOrder{}, ui.SortOrder{}
			t.restoreSort = false
			t.message = ""
			if t.index != nil {
				t.view = t.index.WithHeader(header)
			}
			t.resetRows()
		}
		ui.Spacer(c)
		if a.barButton(c, "csv-source", locales.CsvSource()).Clicked() {
			a.post(func() { a.csvToSource(v, t.selected) })
		}
	})
}

func (t *csvViewer) resetRows() {
	t.clearPages()
	t.selected = 0
	t.list.ScrollTo(0, ui.Start)
}

func (a *app) followCSVSort(t *csvViewer) {
	if t.sorting != nil {
		if t.pending == t.sort {
			return
		}
		t.cancelSort()
	}
	if t.sort == t.applied {
		return
	}
	t.message = ""
	view := t.index.WithHeader(!t.noHeader)
	if t.sort.Column == "" {
		t.view, t.applied = view, t.sort
		t.resetRows()
		return
	}
	col, err := strconv.Atoi(t.sort.Column)
	if err != nil || col < 0 || col >= view.ColumnCount() {
		t.sort = t.applied
		t.restoreSort = false
		return
	}
	t.pending = t.sort
	sort, file, name := t.sort, t.file, filepath.Base(t.revision.path)
	t.sorting = mediaTask(a, t.ctx, func(ctx context.Context) (*media.CSV, error) {
		sorted, err := view.SortContext(ctx, col, sort.Descending)
		if err == nil {
			err = file.version()
		}
		return sorted, err
	}, nil, func(sorted *media.CSV, err error) {
		t.sorting = nil
		restore := t.restoreSort
		t.restoreSort = false
		if err != nil {
			t.message = csvError(err, name)
			t.sort = t.applied
			return
		}
		t.view, t.applied = sorted, sort
		if restore {
			t.clearPages()
		} else {
			t.resetRows()
		}
	})
}

func (t *csvViewer) row(i int) *media.CSVRow {
	for _, page := range t.pages {
		if i >= page.start && i-page.start < len(page.rows) {
			return &page.rows[i-page.start]
		}
	}
	return nil
}

func (a *app) loadCSVPage(t *csvViewer, start int) {
	if t.paging != nil {
		return
	}
	view, file := t.view, t.file
	t.paging = mediaTask(a, t.ctx, func(ctx context.Context) ([]media.CSVRow, error) {
		rows, err := view.SliceContext(ctx, start, csvPageRows)
		if err == nil {
			err = file.version()
		}
		if err != nil {
			return nil, err
		}
		for i := range rows {
			// A visible cell is one line. Copy reads full fields from
			// the source again when requested.
			limit := min(120, 1024/max(1, len(rows[i].Fields)))
			for j := range rows[i].Fields {
				rows[i].Fields[j] = strings.Clone(cellLine(rows[i].Fields[j], limit))
			}
		}
		return rows, nil
	}, nil, func(rows []media.CSVRow, err error) {
		t.paging = nil
		if err != nil {
			t.err = err
			t.clearPages()
			t.cancelSort()
			t.cancelCopy()
			t.stop()
			t.file, t.index, t.view = nil, nil, nil
			return
		}
		if len(t.pages) == csvPageMax {
			copy(t.pages, t.pages[1:])
			t.pages = t.pages[:csvPageMax-1]
		}
		t.pages = append(t.pages, csvPage{start, rows})
	})
}

func (a *app) csvGrid(c *ui.Context, v *viewer) {
	t, p := v.csv, a.pal
	head := t.view.Header()
	columns := make([]ui.TableColumn, 1, 1+t.view.ColumnCount())
	columns[0] = ui.TableColumn{ID: "#", Title: "#", Width: 64, Align: ui.End, Fixed: true, RowHeader: true}
	for i := range t.view.ColumnCount() {
		title := strconv.Itoa(i + 1)
		if i < len(head) && head[i] != "" {
			title = cellLine(head[i], 120)
		}
		columns = append(columns, ui.TableColumn{ID: strconv.Itoa(i), Title: title, MinWidth: 64, Width: 135, Sortable: true})
	}
	t.list.compact()
	t.list.Selected, t.list.Sort = &t.selected, &t.sort
	t.list.CellMenu = func(m *ui.Menu, i, col int) {
		if col > 0 && m.Item(locales.CsvCopyCell()).Chosen() {
			a.copyCSV(t, i, col-1)
		}
		if m.Item(locales.CsvCopyRow()).Chosen() {
			a.copyCSV(t, i, -1)
		}
	}
	table := ui.Table(c.Key("csv-grid"), &t.list.ListState, columns, t.view.RowCount(), func(i, j int) {
		row := t.row(i)
		if row == nil {
			a.loadCSVPage(t, i/csvPageRows*csvPageRows)
			return
		}
		color := p.text
		var value string
		switch {
		case j == 0:
			value, color = strconv.Itoa(row.Line), p.gutterNow
		case j-1 < len(row.Fields):
			value = row.Fields[j-1]
		}
		if value != "" {
			text := ui.Text(c, value).Font(a.font.family).FontSize(min(13, a.font.size)).FontFeatures("tnum").SingleLine()
			if t.selected != i {
				text.TextColor(color)
			}
		}
	}).Bind(&v.pane).Grow(1).Label(locales.PreviewLabel(v.doc.name()))
	a.takeKeys(table, placeViewer, func(ev ui.InputEvent) bool {
		if ev.Kind == ui.InputCommand && ev.Text == "copy" ||
			ev.Kind == ui.InputKeyDown && ev.Key == ui.KeyC && ev.Mods&(ui.Super|ui.Ctrl) != 0 {
			a.copyCSV(t, t.selected, -1)
			return true
		}
		return false
	})
	if table.Submitted() {
		a.post(func() { a.csvToSource(v, t.selected) })
	}
}

func (a *app) csvToSource(v *viewer, selected int) {
	line := 0
	if row := v.csv.row(selected); row != nil {
		line = row.Line
	}
	for _, ed := range v.doc.views {
		if ed.preview != v {
			continue
		}
		a.setPreview(ed, false)
		if line > 0 {
			ed.whenRead(func(d *editor) { d.selectLine(line, 1) })
		}
		return
	}
}

func (a *app) copyCSV(t *csvViewer, i, col int) {
	if t.copying != nil || t.view == nil || i < 0 || i >= t.view.RowCount() {
		return
	}
	view, file, ctx := t.view, t.file, t.ctx
	t.copying = mediaTask(a, ctx, func(ctx context.Context) (string, error) {
		rows, err := view.SliceContext(ctx, i, 1)
		var value string
		if err == nil {
			if col < 0 {
				value, err = view.RawRow(rows[0])
			} else if col < len(rows[0].Fields) {
				value = rows[0].Fields[col]
			}
		}
		if err == nil {
			err = file.version()
		}
		return value, err
	}, nil, func(value string, err error) {
		t.copying = nil
		if err != nil {
			t.message = err.Error()
			return
		}
		a.services.WriteClipboard(value)
	})
}
