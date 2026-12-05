package media_test

import (
	"bytes"
	"fmt"
	"slices"
	"strings"
	"testing"

	"lidelle/internal/kernel/media"
)

func TestCSVIndexPagingAndStableSorting(t *testing.T) {
	var source strings.Builder
	source.WriteString("\ufeffname,value,last\r\n\r\n")
	for i := range 260 {
		if i == 127 {
			source.WriteString("\r\n")
		}
		fmt.Fprintf(&source, "%03d,%s,\r\n", i, []string{"z", "a"}[i%2])
	}
	raw := source.String()
	table, err := media.IndexCSV(strings.NewReader(raw), int64(len(raw)), 0)
	if err != nil {
		t.Fatal(err)
	}
	if table.Delimiter() != ',' || table.RowCount() != 261 || table.ColumnCount() != 3 || len(table.Diagnostics()) != 0 {
		t.Fatalf("index = %q, %d rows, %d cols, %+v", table.Delimiter(), table.RowCount(), table.ColumnCount(), table.Diagnostics())
	}
	page, err := table.Slice(127, 3)
	if err != nil || len(page) != 3 {
		t.Fatalf("page = %+v, %v", page, err)
	}
	for index, wantLine := range []int{129, 131, 132} {
		if page[index].Index != 127+index || page[index].Line != wantLine || page[index].Fields[2] != "" {
			t.Errorf("row %d = %+v", index, page[index])
		}
	}
	sorted, err := table.Sort(1, false)
	if err != nil {
		t.Fatal(err)
	}
	first, err := sorted.Slice(0, 5)
	if err != nil || len(first) != 5 {
		t.Fatalf("sorted page = %+v, %v", first, err)
	}
	for i, row := range first {
		if row.Index != 2*(i+1) || row.Fields[1] != "a" {
			t.Errorf("stable sorted row %d = %+v", i, row)
		}
	}
	across, err := sorted.Slice(62, 5)
	if err != nil || len(across) != 5 || across[2].Index != 130 {
		t.Errorf("sorted page across checkpoint = %+v, %v", across, err)
	}
	original, err := table.Slice(0, 1)
	if err != nil || original[0].Fields[0] != "name" {
		t.Errorf("original table changed = %+v, %v", original, err)
	}
}

func TestCSVHeaderAndTypedSort(t *testing.T) {
	raw := "地点,读数,标签\n\n\"北风, 一级\",12.5,2\n东河,3.2,aa\n南站,28.7,2\n西站,4.8,12\n同值,4.80,aa\n"
	base, err := media.ParseCSV([]byte(raw), ',')
	if err != nil || !base.LooksLikeHeader() || base.HasHeader() {
		t.Fatalf("raw CSV view failed to detect the optional header: %v", err)
	}
	table := base.WithHeader(true)
	if !slices.Equal(table.Header(), []string{"地点", "读数", "标签"}) || table.RowCount() != 5 {
		t.Fatalf("header = %v, data rows = %d", table.Header(), table.RowCount())
	}
	for _, tc := range []struct {
		name       string
		column     int
		descending bool
		lines      []int
	}{
		{"numeric ascending", 1, false, []int{4, 6, 7, 3, 5}},
		{"numeric descending", 1, true, []int{5, 3, 6, 7, 4}},
		{"mixed lexical ascending", 2, false, []int{6, 3, 5, 4, 7}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			sorted, err := table.Sort(tc.column, tc.descending)
			if err != nil {
				t.Fatal(err)
			}
			rows, err := sorted.Slice(0, 20)
			var lines []int
			for _, row := range rows {
				lines = append(lines, row.Line)
				if row.Line == 3 && row.Fields[0] != "北风, 一级" {
					t.Fatalf("quoted field was split: %v", row.Fields)
				}
			}
			if err != nil || !slices.Equal(lines, tc.lines) || !slices.Equal(table.Header(), sorted.Header()) {
				t.Fatalf("sorted lines = %v, header = %v, err = %v", lines, sorted.Header(), err)
			}
		})
	}
	rows, err := table.WithHeader(false).Slice(0, 1)
	if err != nil || len(rows) != 1 || rows[0].Line != 1 || rows[0].Fields[1] != "读数" {
		t.Fatalf("disabled header did not restore the first record: %v, %v", rows, err)
	}
}

func TestCSVMultilineTSVAndClipboard(t *testing.T) {
	raw := []byte("a\tb\tc\r\n1\t\"跨\r\n行\"\"🙂\"\t\r\n")
	table, err := media.ParseCSV(raw, 0)
	if err != nil {
		t.Fatal(err)
	}
	clear(raw)
	if table.Delimiter() != '\t' {
		t.Fatalf("delimiter = %q", table.Delimiter())
	}
	rows, err := table.Slice(1, 10)
	if err != nil || len(rows) != 1 || !slices.Equal(rows[0].Fields, []string{"1", "跨\n行\"🙂", ""}) {
		t.Fatalf("multiline TSV = %+v, %v", rows, err)
	}
	encoded, err := table.SerializeRow(rows[0].Fields)
	if err != nil || encoded != "1\t\"跨\r\n行\"\"🙂\"\t" {
		t.Errorf("clipboard row = %q, %v", encoded, err)
	}
	cell, err := table.SerializeCell("a\tb")
	if err != nil || cell != "\"a\tb\"" {
		t.Errorf("clipboard cell = %q, %v", cell, err)
	}
	empty, err := table.SerializeCell("")
	if err != nil || empty != `""` {
		t.Errorf("empty clipboard cell = %q, %v", empty, err)
	}
}

func TestCSVDiagnosticsKeepPhysicalOffsets(t *testing.T) {
	source := []byte("\ufeffa,b\r\n\r\n1,\"中\r\nabc\"bad\r\n3,x\"y\r\n4,ok\r\n")
	table, err := media.ParseCSV(source, ',')
	if err != nil {
		t.Fatal(err)
	}
	problems := table.Diagnostics()
	if len(problems) != 2 {
		t.Fatalf("parse diagnostics = %+v", problems)
	}
	for i, test := range []struct {
		line, column, offset int
	}{
		{4, 4, bytes.Index(source, []byte("\"bad"))},
		{5, 4, bytes.Index(source, []byte("\"y"))},
	} {
		actual := problems[i]
		if actual.Line != test.line || actual.Column != test.column || actual.Offset != int64(test.offset) {
			t.Errorf("diagnostic %d = %+v; want %v", i, actual, test)
		}
	}
	rows, err := table.Slice(1, 3)
	if err != nil || len(rows) != 3 || rows[0].Line != 3 || rows[2].Line != 6 ||
		!slices.Equal(rows[2].Fields, []string{"4", "ok"}) {
		t.Errorf("partial CSV rows = %+v, %v", rows, err)
	}
}

func TestSVGGeometryAndModes(t *testing.T) {
	native := media.InspectSVG([]byte("\ufeff" + `<svg xmlns="http://www.w3.org/2000/svg" width="12px" height="3.5cm" viewBox="-2,0 24 31"><path d="M0 0L2 3"/></svg>`))
	if !native.Safe || native.Mode != media.Native || native.Width == nil || native.Width.Value != 12 ||
		native.Width.Unit != "px" || native.Height == nil || native.Height.Value != 3.5 ||
		native.ViewBox == nil || *native.ViewBox != (media.SVGViewBox{MinX: -2, Width: 24, Height: 31}) {
		t.Fatalf("basic SVG = %+v", native)
	}
	complex := media.InspectSVG([]byte(`<svg xmlns:xlink="http://www.w3.org/1999/xlink"><filter id="f"/><pattern/><foreignObject><div>Text</div></foreignObject><image xlink:href="data:image/png;base64,AA=="/><animateTransform/><g filter="url(#f)"/></svg>`))
	if !complex.Safe || complex.Mode != media.WebViewImage || len(complex.Warnings) != 5 || len(complex.Diagnostics) != 0 {
		t.Errorf("complex SVG = %+v", complex)
	}
	geometry := media.InspectSVG([]byte(`<svg width="10rem" height="-1" viewBox="0,,0,1,1"/>`))
	if !geometry.Safe || geometry.Width == nil || geometry.Width.Unit != "rem" || geometry.Height != nil ||
		geometry.ViewBox != nil || len(geometry.Warnings) != 2 {
		t.Errorf("invalid geometry = %+v", geometry)
	}
}

func TestSVGRejectsUnsafeAndMalformedDocuments(t *testing.T) {
	tests := []struct{ name, source, code string }{
		{"script", `<svg><script/></svg>`, "svg.script"},
		{"event", `<svg><rect onload="x"/></svg>`, "svg.event"},
		{"javascript", `<svg><a href="java&#x09;script:foo"/></svg>`, "svg.javascript"},
		{"external", `<svg><image href="https://example.invalid/x.png"/></svg>`, "svg.external"},
		{"relative", `<svg><use href="other.svg#glyph"/></svg>`, "svg.external"},
		{"file", `<svg><image href="file:///fixture.png"/></svg>`, "svg.external"},
		{"css", `<svg><style>g { fill: url(//example.invalid/x); }</style></svg>`, "svg.external"},
		{"escaped-css", `<svg><g style="fill: u\72l(other.svg#x)"/></svg>`, "svg.external"},
		{"directive", `<!DOCTYPE svg [<!ENTITY data SYSTEM "file:///fixture">]><svg/>`, "svg.directive"},
		{"broken-xml", `<svg><g></svg>`, "svg.xml"},
		{"second-root", `<svg/><svg/>`, "svg.root"},
		{"trailing-text", `<svg/>extra`, "svg.xml"},
		{"other-root", `<x/>`, "svg.root"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			out := media.InspectSVG([]byte(tc.source))
			found := false
			for _, d := range out.Diagnostics {
				if d.Code == tc.code && d.Span.Start <= d.Span.End && d.Span.End <= len(tc.source) {
					found = true
				}
			}
			if out.Safe || out.Mode != media.Blocked || !found {
				t.Errorf("inspection = %+v, want %q", out, tc.code)
			}
		})
	}
	huge := media.InspectSVG(make([]byte, media.MaxSVGBytes+1))
	if huge.Safe || huge.Mode != media.Blocked || len(huge.Diagnostics) != 1 || huge.Diagnostics[0].Code != "svg.size" {
		t.Errorf("oversized SVG = %+v", huge)
	}
}
