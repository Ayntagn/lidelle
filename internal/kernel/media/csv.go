// Package media inspects source data for the editor's media previews.
package media

import (
	"bufio"
	"bytes"
	"cmp"
	"context"
	"encoding/csv"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"slices"
	"strconv"
	"strings"
	"unicode"
)

const (
	csvStride         = 128
	csvSampleSize     = 64 << 10
	csvMaxRecordBytes = 512 << 10
	csvMaxColumns     = 256
	csvMaxCheckpoints = 1 << 19
	csvMaxDiagnostics = 256
	csvSortBudget     = 24 << 20
)

var (
	ErrCSVPreviewLimit = errors.New("CSV exceeds the table preview limit")
	ErrCSVSortLimit    = errors.New("CSV sort exceeds its memory budget")
)

type CSVRow struct {
	Index  int // zero-based original record ordinal
	Line   int // one-based physical line in the source
	Fields []string
	start  int64 // offset before any blank lines the reader skips
	end    int64
}

type CSVDiagnostic struct {
	Line, Column int   // one-based, with columns measured in bytes
	Offset       int64 // byte offset in the original file
	Message      string
}

type csvCheckpoint struct {
	offset int64
	line   int
}

// CSV is a view over immutable source bytes. Records are decoded on demand.
type CSV struct {
	source      io.ReaderAt
	size        int64
	dataOffset  int64
	delimiter   rune
	crlf        bool
	rows        int
	columns     int
	checkpoints []csvCheckpoint
	diagnostics []CSVDiagnostic
	order       []int
	first       []string
	textHeader  bool
	header      bool
}

// ParseCSV takes ownership of a copy of source. A zero delimiter chooses
// between comma and tab from a sample of the input.
func ParseCSV(source []byte, delimiter rune) (*CSV, error) {
	return IndexCSV(bytes.NewReader(bytes.Clone(source)), int64(len(source)), delimiter)
}

// IndexCSV indexes an existing ReaderAt, which must remain readable and
// unchanged while the table or any view derived from it is in use.
func IndexCSV(source io.ReaderAt, size int64, delimiter rune) (*CSV, error) {
	if source == nil || size < 0 {
		return nil, fmt.Errorf("invalid CSV source")
	}
	if delimiter != 0 && delimiter != ',' && delimiter != '\t' {
		return nil, fmt.Errorf("CSV delimiter must be comma, tab, or zero for automatic detection")
	}
	table := &CSV{source: source, size: size, delimiter: delimiter}
	sample := make([]byte, min(size, csvSampleSize))
	if _, err := io.ReadFull(io.NewSectionReader(source, 0, size), sample); err != nil {
		return nil, fmt.Errorf("read CSV sample: %w", err)
	}
	if bytes.HasPrefix(sample, []byte("\xef\xbb\xbf")) {
		table.dataOffset = 3
		sample = sample[3:]
	}
	if firstLF := bytes.IndexByte(sample, '\n'); firstLF > 0 {
		table.crlf = sample[firstLF-1] == '\r'
	}
	if delimiter == 0 {
		table.delimiter = ','
		if delimiterScore(sample, '\t') > delimiterScore(sample, ',') {
			table.delimiter = '\t'
		}
	}
	r := table.reader(table.dataOffset)
	r.ReuseRecord = true
	for {
		start := table.dataOffset + r.InputOffset()
		fields, line, problem, err := r.record()
		if errors.Is(err, io.EOF) {
			return table, nil
		}
		if err != nil {
			return nil, fmt.Errorf("index CSV row %d: %w", table.rows, err)
		}
		if table.rows == 0 {
			table.first = slices.Clone(fields)
			table.textHeader = problem == nil && len(fields) != 0 && slices.IndexFunc(fields, func(field string) bool {
				_, numeric := csvNumber(field)
				return numeric || strings.ContainsRune(field, '\n') || !strings.ContainsFunc(field, unicode.IsLetter)
			}) == -1
		}
		checkpoint := table.rows%csvStride == 0
		if checkpoint && len(table.checkpoints) >= csvMaxCheckpoints {
			return nil, ErrCSVPreviewLimit
		}
		report := problem != nil && len(table.diagnostics) < csvMaxDiagnostics
		if checkpoint || report {
			end := table.dataOffset + r.InputOffset()
			physical, err := table.recordStart(start, end)
			if err != nil {
				return nil, err
			}
			if checkpoint {
				table.checkpoints = append(table.checkpoints, csvCheckpoint{physical, line})
			}
			if report {
				offset, err := table.problemOffset(physical, end, problem.Line-problem.StartLine, problem.Column)
				if err != nil {
					return nil, err
				}
				table.diagnostics = append(table.diagnostics, CSVDiagnostic{
					Line: problem.Line, Column: problem.Column, Offset: offset, Message: problem.Err.Error(),
				})
			}
		}
		table.columns = max(table.columns, len(fields))
		table.rows++
	}
}

func (c *CSV) Delimiter() rune              { return c.delimiter }
func (c *CSV) RowCount() int                { return c.rows - c.headerRows() }
func (c *CSV) ColumnCount() int             { return c.columns }
func (c *CSV) Diagnostics() []CSVDiagnostic { return slices.Clone(c.diagnostics) }

// LooksLikeHeader reports whether the first record contains text labels
// followed by at least one record. Text-only data may need a manual override.
func (c *CSV) LooksLikeHeader() bool { return c.textHeader && c.rows > 1 }

func (c *CSV) HasHeader() bool { return c.header }

func (c *CSV) Header() []string {
	if !c.header {
		return nil
	}
	return slices.Clone(c.first)
}

// WithHeader returns a view in source order with or without the first record
// reserved as column labels.
func (c *CSV) WithHeader(enabled bool) *CSV {
	view := *c
	view.header = enabled && c.rows > 0
	view.order = nil
	return &view
}

func (c *CSV) headerRows() int {
	if c.header {
		return 1
	}
	return 0
}

type csvReader struct {
	*csv.Reader
	input *csvRecordInput
}

type csvRecordInput struct {
	reader    *io.SectionReader
	remaining int
}

func (i *csvRecordInput) Read(p []byte) (int, error) {
	if i.remaining == 0 {
		return 0, ErrCSVPreviewLimit
	}
	n, err := i.reader.Read(p[:min(len(p), i.remaining)])
	i.remaining -= n
	return n, err
}

func (c *CSV) reader(offset int64) csvReader {
	input := &csvRecordInput{reader: io.NewSectionReader(c.source, offset, c.size-offset)}
	reader := csv.NewReader(input)
	reader.Comma, reader.FieldsPerRecord = c.delimiter, -1
	return csvReader{Reader: reader, input: input}
}

func delimiterScore(sample []byte, delimiter rune) int {
	reader := csv.NewReader(bytes.NewReader(sample))
	reader.Comma, reader.FieldsPerRecord = delimiter, -1
	frequencies := make(map[int]int)
	consistent, multi, bad := 0, 0, 0
	for range 24 {
		fields, err := reader.Read()
		if err == io.EOF {
			break
		}
		if err != nil {
			bad++
			continue
		}
		if len(fields) > 1 {
			multi++
			frequencies[len(fields)]++
			consistent = max(consistent, frequencies[len(fields)])
		}
	}
	return 4*consistent + multi - bad
}

func (r csvReader) record() ([]string, int, *csv.ParseError, error) {
	// encoding/csv reads ahead into a buffer. Allow read-ahead while
	// enforcing the record budget on the actual bytes consumed.
	r.input.remaining = csvMaxRecordBytes + 4096
	start := r.InputOffset()
	fields, err := r.Read()
	if r.InputOffset()-start > csvMaxRecordBytes || len(fields) > csvMaxColumns {
		return nil, 0, nil, ErrCSVPreviewLimit
	}
	if err != nil {
		if problem, ok := err.(*csv.ParseError); ok {
			return fields, problem.StartLine, problem, nil
		}
		return nil, 0, nil, err
	}
	line, _ := r.FieldPos(0)
	return fields, line, nil, nil
}

// CSV's InputOffset is before any blank lines the reader skipped to find this
// record. Checkpoints start at the record itself so line numbers restart there.
func (c *CSV) recordStart(start, end int64) (int64, error) {
	reader := bufio.NewReader(io.NewSectionReader(c.source, start, end-start))
	at := start
	for {
		prefix, err := reader.Peek(2)
		if err != nil && err != io.EOF {
			return 0, err
		}
		skip := 0
		switch {
		case bytes.HasPrefix(prefix, []byte{'\n'}):
			skip = 1
		case bytes.HasPrefix(prefix, []byte{'\r', '\n'}):
			skip = 2
		default:
			return at, nil
		}
		_, _ = reader.Discard(skip)
		at += int64(skip)
	}
}

func (c *CSV) problemOffset(start, end int64, lines, column int) (int64, error) {
	reader := bufio.NewReader(io.NewSectionReader(c.source, start, end-start))
	at := start
	for lines > 0 {
		part, err := reader.ReadSlice('\n')
		at += int64(len(part))
		switch err {
		case nil:
			lines--
		case bufio.ErrBufferFull:
		case io.EOF:
			return at, nil
		default:
			return 0, err
		}
	}
	return min(end, at+int64(max(0, column-1))), nil
}

// Slice reads rows in view order. A page extending beyond the last row is clipped.
func (c *CSV) Slice(startRow, count int) ([]CSVRow, error) {
	return c.SliceContext(context.Background(), startRow, count)
}

// SliceContext is Slice with cancellation between records, including
// records skipped between a checkpoint and the rows requested.
func (c *CSV) SliceContext(ctx context.Context, startRow, count int) ([]CSVRow, error) {
	if startRow < 0 || count < 0 {
		return nil, fmt.Errorf("CSV page start and count must be nonnegative")
	}
	if startRow >= c.RowCount() || count == 0 {
		return nil, nil
	}
	count = min(count, c.RowCount()-startRow)
	rows := make([]CSVRow, count)
	if c.order == nil {
		first := startRow + c.headerRows()
		if err := c.visitRows(ctx, first, count, func(row CSVRow) error {
			rows[row.Index-first] = row
			return nil
		}); err != nil {
			return nil, err
		}
		return rows, nil
	}
	type target struct{ original, output int }
	targets := make([]target, count)
	for i, index := range c.order[startRow : startRow+count] {
		targets[i] = target{index, i}
	}
	slices.SortFunc(targets, func(a, b target) int { return cmp.Compare(a.original, b.original) })
	for first := 0; first < len(targets); {
		last := first + 1
		base := targets[first].original
		for last < len(targets) && targets[last].original/csvStride == base/csvStride {
			last++
		}
		next := first
		err := c.visitRows(ctx, base, targets[last-1].original-base+1, func(row CSVRow) error {
			if row.Index == targets[next].original {
				rows[targets[next].output] = row
				next++
			}
			return nil
		})
		if err != nil {
			return nil, err
		}
		first = last
	}
	return rows, nil
}

func (c *CSV) visitRows(ctx context.Context, start, count int, visit func(CSVRow) error) error {
	if count == 0 {
		return nil
	}
	checkpoint := c.checkpoints[start/csvStride]
	reader := c.reader(checkpoint.offset)
	for index := start / csvStride * csvStride; index < start+count; index++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		from := checkpoint.offset + reader.InputOffset()
		fields, line, _, err := reader.record()
		if err != nil {
			if errors.Is(err, io.EOF) {
				err = io.ErrUnexpectedEOF
			}
			return fmt.Errorf("read CSV row %d: %w", index, err)
		}
		if index >= start {
			row := CSVRow{Index: index, Line: checkpoint.line + line - 1, Fields: fields,
				start: from, end: checkpoint.offset + reader.InputOffset()}
			if err := visit(row); err != nil {
				return err
			}
		}
	}
	return nil
}

// Sort returns a stable view of a zero-based data column. A column whose
// nonblank values are all finite numbers sorts numerically. Other columns
// sort lexicographically, with missing fields treated as empty strings.
func (c *CSV) Sort(column int, descending bool) (*CSV, error) {
	return c.SortContext(context.Background(), column, descending)
}

// SortContext bounds the column keys and observes cancellation while
// reading them from the file.
func (c *CSV) SortContext(ctx context.Context, column int, descending bool) (*CSV, error) {
	if column < 0 || column >= c.columns {
		return nil, fmt.Errorf("CSV column %d is out of range", column)
	}
	first, count := c.headerRows(), c.RowCount()
	// Per record, budget a string header, the view order, and its numeric
	// key. Text bytes are charged as they are read.
	const sortKeyBytes = 32
	if count > csvSortBudget/sortKeyBytes {
		return nil, ErrCSVSortLimit
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	remaining := csvSortBudget - count*sortKeyBytes
	keys := make([]string, count)
	if err := c.visitRows(ctx, first, count, func(row CSVRow) error {
		if column < len(row.Fields) {
			field := row.Fields[column]
			if len(field) > remaining {
				return ErrCSVSortLimit
			}
			remaining -= len(field)
			keys[row.Index-first] = strings.Clone(field)
		}
		return nil
	}); err != nil {
		return nil, err
	}
	view := *c
	view.order = make([]int, count)
	for i := range view.order {
		view.order[i] = first + i
	}
	if c.order != nil {
		copy(view.order, c.order)
	}
	numbers := csvNumbers(keys)
	slices.SortStableFunc(view.order, func(i, j int) int {
		if descending {
			i, j = j, i
		}
		i, j = i-first, j-first
		if numbers != nil {
			order := cmp.Compare(numbers[i], numbers[j])
			if order == 0 && keys[i] != keys[j] && !math.IsInf(numbers[i], 0) {
				return compareCSVNumberTies(keys[i], keys[j])
			}
			return order
		}
		return strings.Compare(keys[i], keys[j])
	})
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	return &view, nil
}

// Distinct decimals can round to the same float64, including integer
// identifiers above 2⁵³. Resolve those ties using the input's precision.
func compareCSVNumberTies(a, b string) int {
	a, b = strings.ReplaceAll(strings.TrimSpace(a), "_", ""), strings.ReplaceAll(strings.TrimSpace(b), "_", "")
	precision := uint(4*max(len(a), len(b)) + 64)
	left, _, leftErr := big.ParseFloat(a, 0, precision, big.ToNearestEven)
	right, _, rightErr := big.ParseFloat(b, 0, precision, big.ToNearestEven)
	if leftErr != nil || rightErr != nil {
		return 0
	}
	return left.Cmp(right)
}

func csvNumber(value string) (float64, bool) {
	number, err := strconv.ParseFloat(strings.TrimSpace(value), 64)
	return number, err == nil && !math.IsInf(number, 0) && !math.IsNaN(number)
}

func csvNumbers(keys []string) []float64 {
	var numbers []float64
	for i, key := range keys {
		if strings.TrimSpace(key) == "" {
			continue
		}
		number, ok := csvNumber(key)
		if !ok {
			return nil
		}
		if numbers == nil {
			numbers = make([]float64, len(keys))
		}
		numbers[i] = number
	}
	if numbers != nil {
		for i, key := range keys {
			if strings.TrimSpace(key) == "" {
				numbers[i] = math.Inf(-1)
			}
		}
	}
	return numbers
}

func (c *CSV) SerializeCell(value string) (string, error) {
	return c.SerializeRow([]string{value})
}

// RawRow returns the original record, with the exact quoting and embedded
// line endings from the source. It omits only the final record separator.
func (c *CSV) RawRow(row CSVRow) (string, error) {
	if row.start < c.dataOffset || row.end <= row.start || row.end > c.size ||
		row.end-row.start > csvMaxRecordBytes {
		return "", fmt.Errorf("invalid CSV record range")
	}
	start, err := c.recordStart(row.start, row.end)
	if err != nil {
		return "", err
	}
	data := make([]byte, row.end-start)
	if _, err := io.ReadFull(io.NewSectionReader(c.source, start, row.end-start), data); err != nil {
		return "", err
	}
	if content, ended := bytes.CutSuffix(data, []byte{'\n'}); ended {
		data = bytes.TrimSuffix(content, []byte{'\r'})
	}
	return string(data), nil
}

// SerializeRow encodes a clipboard record without its trailing line ending.
func (c *CSV) SerializeRow(fields []string) (string, error) {
	if len(fields) == 1 && fields[0] == "" {
		return `""`, nil
	}
	var out strings.Builder
	writer := csv.NewWriter(&out)
	writer.Comma = c.delimiter
	if err := writer.Write(fields); err != nil {
		return "", err
	}
	writer.Flush()
	if err := writer.Error(); err != nil {
		return "", err
	}
	result := strings.TrimSuffix(out.String(), "\n")
	if c.crlf {
		result = strings.ReplaceAll(result, "\n", "\r\n")
	}
	return result, nil
}
