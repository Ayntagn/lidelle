package media

import (
	"context"
	"errors"
	"strings"
	"testing"
)

func TestCSVSortDistinguishesLargeDecimals(t *testing.T) {
	const raw = "id,name\n9007199254740993,larger\n9007199254740992,smaller\n9007199254740992.0,equal\n"
	table, err := IndexCSV(strings.NewReader(raw), int64(len(raw)), ',')
	if err != nil {
		t.Fatal(err)
	}
	sorted, err := table.WithHeader(true).Sort(0, false)
	if err != nil {
		t.Fatal(err)
	}
	rows, err := sorted.Slice(0, 3)
	if err != nil || len(rows) != 3 || rows[0].Fields[1] != "smaller" || rows[1].Fields[1] != "equal" || rows[2].Fields[1] != "larger" {
		t.Fatalf("sorted rows = %+v, %v", rows, err)
	}
}

func TestCSVRawRowKeepsOriginalQuotes(t *testing.T) {
	const raw = "name\tvalue\r\n\r\n\"simple\"\t\"a\r\nb\"\"c\"\r\n"
	table, err := IndexCSV(strings.NewReader(raw), int64(len(raw)), '\t')
	if err != nil {
		t.Fatal(err)
	}
	view := table.WithHeader(true)
	rows, err := view.Slice(0, 1)
	if err != nil || len(rows) != 1 || rows[0].Line != 3 {
		t.Fatalf("multiline row = %+v, %v", rows, err)
	}
	if got, err := view.RawRow(rows[0]); got != "\"simple\"\t\"a\r\nb\"\"c\"" || err != nil {
		t.Fatalf("raw row = %q, %v", got, err)
	}
}

func TestCSVPreviewAndSortBudgets(t *testing.T) {
	for _, raw := range []string{
		strings.Repeat("a", csvMaxRecordBytes+1) + "\n",
		"\"" + strings.Repeat("a\n", csvMaxRecordBytes) + "\"",
		strings.Repeat(",", csvMaxColumns) + "\n",
	} {
		if _, err := IndexCSV(strings.NewReader(raw), int64(len(raw)), ','); !errors.Is(err, ErrCSVPreviewLimit) {
			t.Errorf("oversized record error = %v", err)
		}
	}
	const short = "title\none\ntwo"
	view, err := IndexCSV(strings.NewReader(short), int64(len(short)), ',')
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := view.SortContext(ctx, 0, false); !errors.Is(err, context.Canceled) {
		t.Errorf("canceled sort error = %v", err)
	}
	view.rows = csvSortBudget/32 + 1
	if _, err := view.Sort(0, false); !errors.Is(err, ErrCSVSortLimit) {
		t.Errorf("over-budget sort error = %v", err)
	}
}
