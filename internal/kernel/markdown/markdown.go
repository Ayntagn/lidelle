// Package markdown projects the GFM parser into source-addressable document data.
package markdown

import (
	"context"
	"sort"
	"strconv"
	"strings"
	"unicode"

	"github.com/egoist/mygo/ui/markdown/parser"

	"lidelle/internal/kernel/syntax/model"
	"lidelle/internal/kernel/text"
)

type BlockKind string

const (
	Heading       BlockKind = "heading"
	Paragraph     BlockKind = "paragraph"
	Blockquote    BlockKind = "blockquote"
	List          BlockKind = "list"
	ListItem      BlockKind = "list-item"
	CodeBlock     BlockKind = "code-block"
	Table         BlockKind = "table"
	TableRow      BlockKind = "table-row"
	TableCell     BlockKind = "table-cell"
	ThematicBreak BlockKind = "thematic-break"
	HTML          BlockKind = "html"
)

type Alignment uint8

const (
	AlignNone Alignment = iota
	AlignLeft
	AlignCenter
	AlignRight
)

// BlockID is stable for a document at the same source anchor across parses.
type BlockID struct {
	Doc     text.DocID
	Kind    BlockKind
	Start   int
	ordinal int
}

type Block struct {
	ID         BlockID
	Kind       BlockKind
	SourceSpan text.Span
	StartLine  int // inclusive and zero-based
	EndLine    int // inclusive and zero-based
	Level      int
	Slug       string
	Language   string
	CodeSpan   text.Span
	Code       string
	Fenced     bool
	Align      []Alignment
	Ordered    bool
	Number     int
	Tight      bool
	Header     bool
	Inlines    []Inline
	Children   []Block
}

type InlineKind string

const (
	InlineText          InlineKind = "text"
	InlineSoftBreak     InlineKind = "soft-break"
	InlineLineBreak     InlineKind = "line-break"
	InlineCode          InlineKind = "code"
	InlineEmphasis      InlineKind = "emphasis"
	InlineStrong        InlineKind = "strong"
	InlineStrikethrough InlineKind = "strikethrough"
	InlineLink          InlineKind = "link"
	InlineImage         InlineKind = "image"
	InlineHTML          InlineKind = "html"
)

type Inline struct {
	Kind              InlineKind
	Text, Destination string
	Title             string
	SourceSpan        text.Span
	Children          []Inline
}

type HeadingAnchor struct {
	Title, Slug string
	Level, Line int // Line is zero-based
	BlockID     BlockID
	BlockIndex  int // containing top-level block
	SourceSpan  text.Span
}

type TaskItem struct {
	Line       int // one-based, matching MyGo's task callback
	Checked    bool
	MarkerSpan text.Span
}

// Document owns its data. Its slices are read-only and belong to this revision.
type Document struct {
	Ref      text.Ref
	Blocks   []Block
	Headings []HeadingAnchor
	Tasks    []TaskItem
	Symbols  []model.Symbol
}

type projection struct {
	snapshot text.Snapshot
	source   *parser.Document
	document *Document
	sections []model.Section
	used     map[string]bool
	suffix   map[string]int
	ids      map[BlockID]int
}

func ParseMarkdown(ctx context.Context, s text.Snapshot) (Document, error) {
	if err := ctx.Err(); err != nil {
		return Document{}, err
	}
	source := parser.New(parser.GFM)
	source.Set(s.Text())
	doc := Document{Ref: s.Ref()}
	p := projection{
		snapshot: s, source: source, document: &doc,
		used: make(map[string]bool), suffix: make(map[string]int), ids: make(map[BlockID]int),
	}
	for index := range source.Children(0) {
		b, err := p.block(ctx, index, len(doc.Blocks))
		if err != nil {
			return Document{}, err
		}
		doc.Blocks = append(doc.Blocks, b)
	}
	if err := ctx.Err(); err != nil {
		return Document{}, err
	}
	doc.Symbols = model.SectionSymbols(p.sections, len(s.Text()))
	return doc, nil
}

var blockKinds = [...]BlockKind{
	parser.Heading: Heading, parser.Paragraph: Paragraph, parser.Quote: Blockquote,
	parser.List: List, parser.Item: ListItem, parser.CodeBlock: CodeBlock,
	parser.Table: Table, parser.TableRow: TableRow, parser.TableCell: TableCell,
	parser.ThematicBreak: ThematicBreak, parser.HTMLBlock: HTML,
}

func (p *projection) block(ctx context.Context, index, top int) (Block, error) {
	if err := ctx.Err(); err != nil {
		return Block{}, err
	}
	node := p.source.Block(index)
	id := BlockID{Doc: p.snapshot.Ref().Doc, Kind: blockKinds[node.Kind], Start: node.Start}
	ordinal := p.ids[id]
	p.ids[id]++
	id.ordinal = ordinal
	b := Block{
		ID: id, Kind: id.Kind, SourceSpan: text.Span{Start: node.Start, End: node.End},
		StartLine: p.line(node.Start), Level: node.Level, Language: node.Language(),
		Fenced: node.Fenced, Ordered: node.Ordered, Number: node.Number, Tight: node.Tight, Header: node.Header,
	}
	inlines := p.source.Inlines(index)
	b.Inlines = projectInlines(inlines, 0, len(inlines))
	switch b.Kind {
	case Heading:
		p.heading(&b, index, top)
	case TableRow:
		line, _ := p.snapshot.LineSpan(b.StartLine)
		b.SourceSpan.End = line.End
	case CodeBlock:
		b.Code, b.CodeSpan = p.code(index, b)
	case Table:
		for _, alignment := range node.Align {
			b.Align = append(b.Align, Alignment(alignment))
		}
	case ListItem:
		if node.Task != parser.NoTask {
			p.task(node, b.StartLine)
		}
	}
	for child := range p.source.Children(index) {
		sub, err := p.block(ctx, child, top)
		if err != nil {
			return Block{}, err
		}
		b.SourceSpan.End = max(b.SourceSpan.End, sub.SourceSpan.End)
		b.Children = append(b.Children, sub)
	}
	b.EndLine = p.line(b.SourceSpan.End)
	return b, nil
}

func (p *projection) line(offset int) int {
	pos, _ := p.snapshot.Position(offset, text.UTF8)
	return pos.Line
}

func (p *projection) heading(b *Block, index, top int) {
	selection := text.Span{Start: b.SourceSpan.Start, End: b.SourceSpan.Start}
	count := p.source.LineCount(index)
	if count != 0 {
		_, start := p.source.Line(index, 0)
		line, endStart := p.source.Line(index, count-1)
		selection = text.Span{Start: start, End: endStart + len(line)}
	}

	// The parser's leaf range ends at the title text. Include the ATX line
	// ending syntax or the following Setext underline in the source range.
	line, _ := p.snapshot.LineSpan(b.StartLine)
	first := p.snapshot.Text()[b.SourceSpan.Start:line.End]
	markers := len(first) - len(strings.TrimLeft(first, "#"))
	atx := markers > 0 && (markers == len(first) || first[markers] == ' ' || first[markers] == '\t')
	if !atx {
		line, _ = p.snapshot.LineSpan(p.line(selection.End) + 1)
	}
	b.SourceSpan.End = max(b.SourceSpan.End, line.End)

	var plain strings.Builder
	inlineText(&plain, b.Inlines)
	title := strings.TrimSpace(plain.String())
	b.Slug = p.slug(title)
	p.document.Headings = append(p.document.Headings, HeadingAnchor{
		Title: title, Slug: b.Slug, Level: b.Level, Line: b.StartLine,
		BlockID: b.ID, BlockIndex: top, SourceSpan: b.SourceSpan,
	})
	p.sections = append(p.sections, model.Section{Level: b.Level, Symbol: model.Symbol{
		Name: title, Detail: b.Slug, Kind: model.SymbolHeading, Span: b.SourceSpan, SelectionSpan: selection,
	}})
}

var inlineKinds = [...]InlineKind{
	parser.Text: InlineText, parser.SoftBreak: InlineSoftBreak, parser.LineBreak: InlineLineBreak,
	parser.Code: InlineCode, parser.Emphasis: InlineEmphasis, parser.Strong: InlineStrong,
	parser.Strikethrough: InlineStrikethrough, parser.Link: InlineLink, parser.Image: InlineImage, parser.HTML: InlineHTML,
}

func projectInlines(nodes []parser.Inline, from, to int) []Inline {
	var out []Inline
	for i := from; i < to; {
		node := nodes[i]
		out = append(out, Inline{
			Kind: inlineKinds[node.Kind], Text: node.Text, Destination: node.Dest, Title: node.Title,
			SourceSpan: text.Span{Start: node.Start, End: node.End},
			Children:   projectInlines(nodes, i+1, node.Next),
		})
		i = node.Next
	}
	return out
}

func inlineText(out *strings.Builder, nodes []Inline) {
	for _, node := range nodes {
		switch node.Kind {
		case InlineSoftBreak, InlineLineBreak:
			out.WriteByte(' ')
		case InlineText, InlineCode:
			out.WriteString(node.Text)
		}
		inlineText(out, node.Children)
	}
}

func (p *projection) slug(title string) string {
	var out strings.Builder
	for _, r := range title {
		switch {
		case unicode.IsSpace(r):
			out.WriteByte('-')
		case unicode.IsLetter(r), unicode.IsNumber(r), unicode.IsMark(r), r == '-', r == '_':
			out.WriteRune(unicode.ToLower(r))
		}
	}
	base := out.String()
	if base == "" {
		base = "section"
	}
	slug := base
	for p.used[slug] {
		p.suffix[base]++
		slug = base + "-" + strconv.Itoa(p.suffix[base])
	}
	p.used[slug] = true
	return slug
}

func (p *projection) code(index int, b Block) (string, text.Span) {
	count := p.source.LineCount(index)
	if count == 0 {
		line, _ := p.snapshot.LineSpan(b.StartLine)
		offset := min(line.End+1, len(p.snapshot.Text()))
		return "", text.Span{Start: offset, End: offset}
	}
	_, start := p.source.Line(index, 0)
	_, last := p.source.Line(index, count-1)
	lastLine, _ := p.snapshot.LineSpan(p.line(last))
	end := min(lastLine.End+1, len(p.snapshot.Text()))
	return p.source.Lines(index), text.Span{Start: start, End: end}
}

func (p *projection) task(node *parser.Block, line int) {
	lineSpan, _ := p.snapshot.LineSpan(line)
	source := p.snapshot.Text()
	i := node.Start
	if node.Ordered {
		for i < lineSpan.End && source[i] >= '0' && source[i] <= '9' {
			i++
		}
	}
	if i >= lineSpan.End || source[i] != node.Marker {
		return
	}
	i++
	for i < lineSpan.End && (source[i] == ' ' || source[i] == '\t') {
		i++
	}
	if _, ok := taskMarker(source, i+1); ok {
		p.document.Tasks = append(p.document.Tasks, TaskItem{
			Line: line + 1, Checked: node.Task == parser.Checked, MarkerSpan: text.Span{Start: i + 1, End: i + 2},
		})
	}
}

func taskMarker(source string, offset int) (byte, bool) {
	if offset < 1 || offset >= len(source)-1 || source[offset-1] != '[' || source[offset+1] != ']' {
		return 0, false
	}
	b := source[offset]
	return b, b == ' ' || b == 'x' || b == 'X'
}

// BlockForLine returns the top-level block covering a zero-based source line.
func BlockForLine(doc Document, line int) (int, bool) {
	index := sort.Search(len(doc.Blocks), func(i int) bool { return doc.Blocks[i].StartLine > line }) - 1
	if index >= 0 && line <= doc.Blocks[index].EndLine {
		return index, true
	}
	return 0, false
}

func LineForBlock(doc Document, blockIndex int) (int, bool) {
	if blockIndex < 0 || blockIndex >= len(doc.Blocks) {
		return 0, false
	}
	return doc.Blocks[blockIndex].StartLine, true
}

// ToggleTaskEdit returns a single-byte replacement for a one-based task line.
func ToggleTaskEdit(s text.Snapshot, doc Document, line int, checked bool) (offset int, oldByte, newByte byte, ok bool) {
	if s.Ref() != doc.Ref || line < 1 {
		return 0, 0, 0, false
	}
	i := sort.Search(len(doc.Tasks), func(i int) bool { return doc.Tasks[i].Line >= line })
	if i == len(doc.Tasks) || doc.Tasks[i].Line != line || (i+1 < len(doc.Tasks) && doc.Tasks[i+1].Line == line) {
		return 0, 0, 0, false
	}
	task := doc.Tasks[i]
	span, exists := s.LineSpan(line - 1)
	if !exists || task.MarkerSpan.End != task.MarkerSpan.Start+1 ||
		task.MarkerSpan.Start <= span.Start || task.MarkerSpan.End >= span.End {
		return 0, 0, 0, false
	}
	old, valid := taskMarker(s.Text(), task.MarkerSpan.Start)
	if !valid || (old != ' ') != task.Checked || checked == task.Checked {
		return 0, 0, 0, false
	}
	replacement := byte(' ')
	if checked {
		replacement = 'x'
	}
	return task.MarkerSpan.Start, old, replacement, true
}
