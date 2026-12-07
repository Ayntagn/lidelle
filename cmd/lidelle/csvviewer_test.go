package main

import (
	"os"
	"slices"
	"strings"
	"testing"

	"lidelle/internal/pagedtext"
	"lidelle/locales"
)

func TestCSVViewerHeaderSortCopyAndSource(t *testing.T) {
	hs := newHarness(t, true)
	a, tt := hs.a, hs.tt
	path := hs.path("weather.csv")
	const raw = "Station,Reading,Notes\r\n\"north\",12.5,\"line one\r\nline two\"\"q\"\r\nsouth,3.2,clear\r\nwest,28.7,clear\r\neast,4.8,clear\r\ntie,4.80,clear\r\n"
	if err := os.WriteFile(path, []byte(raw), 0o644); err != nil {
		t.Fatal(err)
	}
	a.openFile(path, true)
	hs.until("CSV values", func() bool { return tt.HasText("12.5") })
	ed := a.activeEditor()
	table := ed.preview.csv
	if !table.view.HasHeader() || table.view.RowCount() != 5 || !tt.HasText("Reading") || ed.sync != syncDeferred {
		t.Fatalf("CSV did not default to a lazy table with a fixed header: %q", tt.Texts())
	}
	if err := tt.Click("Reading"); err != nil {
		t.Fatal(err)
	}
	hs.until("numeric ascending order", func() bool { return table.applied.Column == "1" && table.row(4) != nil })
	var numeric []string
	var lines []int
	for i := range table.view.RowCount() {
		row := table.row(i)
		numeric = append(numeric, row.Fields[1])
		lines = append(lines, row.Line)
	}
	if !slices.Equal(numeric, []string{"3.2", "4.8", "4.80", "12.5", "28.7"}) ||
		!slices.Equal(lines, []int{4, 6, 7, 2, 5}) {
		t.Fatalf("ascending data %q, source lines %v", numeric, lines)
	}
	if err := tt.Click("north"); err != nil {
		t.Fatal(err)
	}
	hs.until("selected sorted row", func() bool { return table.selected == 3 })
	tab := a.activeTab()
	a.openFile(hs.path("main.go"), true)
	hs.settle()
	if table.view != nil || table.index != nil || table.file != nil {
		t.Fatal("hidden sorted table kept its cached data")
	}
	col, i := a.locate(tab)
	a.activate(col, i, true)
	hs.until("the restored sorted table", func() bool { return table.applied.Column == "1" && table.row(3) != nil })
	if table.selected != 3 || table.row(3).Line != 2 {
		t.Fatalf("reopening sorted table selected %d, row 3 is %+v", table.selected, table.row(3))
	}

	if err := tt.RightClick("12.5"); err != nil {
		t.Fatal(err)
	}
	hs.settle()
	if err := tt.ChooseMenuItem(locales.CsvCopyCell()); err != nil {
		t.Fatalf("copy cell menu: %v, items %v", err, tt.Menu())
	}
	hs.until("copied table cell", func() bool { return tt.Clipboard() == "12.5" })
	if err := tt.RightClick("12.5"); err != nil {
		t.Fatal(err)
	}
	hs.settle()
	if err := tt.ChooseMenuItem(locales.CsvCopyRow()); err != nil {
		t.Fatal(err)
	}
	const record = "\"north\",12.5,\"line one\r\nline two\"\"q\""
	hs.until("copied original table record", func() bool { return tt.Clipboard() == record })

	if err := tt.Click(locales.CsvHeader()); err != nil {
		t.Fatal(err)
	}
	hs.until("the original header as data", func() bool {
		return !table.view.HasHeader() && table.row(0) != nil && table.row(0).Fields[0] == "Station"
	})
	if table.row(0).Line != 1 || table.view.RowCount() != 6 {
		t.Fatalf("header-off first row = %+v, count %d", table.row(0), table.view.RowCount())
	}

	if err := tt.Click("north"); err != nil {
		t.Fatal(err)
	}
	ctx := table.ctx
	if err := tt.Click(locales.CsvSource()); err != nil {
		t.Fatal(err)
	}
	hs.until("CSV source loaded", func() bool { return ed.preview == nil && !ed.unread() })
	hs.settle()
	if ed.buf.Snapshot().LineAt(ed.sel[1]) != 1 || table.index != nil || len(table.pages) != 0 || ctx.Err() == nil {
		t.Fatalf("Source did not keep the selected line and release resources: line %d", ed.buf.Snapshot().LineAt(ed.sel[1]))
	}
	if err := tt.Click(a.withKey(locales.JsonlShowTable(), "view.togglePreview")); err != nil {
		t.Fatal(err)
	}
	hs.until("table again", func() bool { return ed.preview != nil && ed.preview.csv.row(2) != nil })
}

func TestCSVViewerKeepsLargeTSVSourceLazy(t *testing.T) {
	hs := newHarness(t, false)
	path := hs.path("wide.tsv")
	data := "item\tvalue\n" + strings.Repeat("label\t4.8\n", (pagedtext.Threshold/10)+1)
	if err := os.WriteFile(path, []byte(data), 0o644); err != nil {
		t.Fatal(err)
	}
	hs.a.openFile(path, true)
	hs.until("large TSV header and first page", func() bool {
		ed := hs.a.activeEditor()
		return ed != nil && ed.preview != nil && ed.preview.csv.row(0) != nil
	})
	ed := hs.a.activeEditor()
	view := ed.preview.csv
	if ed.paged != nil || ed.buf.Len() != 0 || view.view.Delimiter() != '\t' || view.view.ColumnCount() != 2 {
		t.Fatal("TSV source was materialized or its delimiter was wrong")
	}
	ctx := view.ctx
	hs.a.openFile(hs.path("main.go"), true)
	hs.settle()
	if view.file != nil || view.index != nil || view.view != nil || view.paging != nil || len(view.pages) != 0 || ctx.Err() == nil {
		t.Fatal("hidden TSV kept its source, index, row cache, or worker")
	}
}
