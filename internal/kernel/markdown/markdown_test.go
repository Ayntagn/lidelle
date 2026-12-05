package markdown_test

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"

	"lidelle/internal/kernel/markdown"
	"lidelle/internal/kernel/text"
)

func TestGFMProjection(t *testing.T) {
	const src = "# **标题** ##\n\n## 标题\n\n标题\n====\n\n> 1. [X] 已完成\n>    - [ ] 嵌套🙂\n\n" +
		"```go title\nfunc main() {}\n```\n\n" +
		"| 中 | A | B |\n| :- | :-: | -: |\n| \\| | *e* | b |\n\n" +
		"---\n\n<div>raw</div>\n\n[链接][ref]\n\n[ref]: /local\n"
	ref := text.Ref{Doc: "md", Revision: 1}
	s := text.NewSnapshot(ref, text.Markdown, "", src)
	doc, err := markdown.ParseMarkdown(t.Context(), s)
	if err != nil {
		t.Fatal(err)
	}
	slugs := make([]string, 0, len(doc.Headings))
	for _, anchor := range doc.Headings {
		slugs = append(slugs, anchor.Slug)
	}
	if !slices.Equal(slugs, []string{"标题", "标题-1", "标题-2"}) {
		t.Fatalf("slugs = %q", slugs)
	}
	if src[doc.Headings[0].SourceSpan.Start:doc.Headings[0].SourceSpan.End] != "# **标题** ##" ||
		src[doc.Headings[2].SourceSpan.Start:doc.Headings[2].SourceSpan.End] != "标题\n====" {
		t.Errorf("incorrect ATX or Setext span: %+v", doc.Headings)
	}
	if len(doc.Symbols) != 2 || len(doc.Symbols[0].Children) != 1 || doc.Symbols[0].Children[0].Name != "标题" {
		t.Errorf("outline = %+v", doc.Symbols)
	}
	if len(doc.Tasks) != 2 {
		t.Fatalf("tasks = %+v", doc.Tasks)
	}
	for i, task := range doc.Tasks {
		wantLine := []int{8, 9}[i]
		wantByte := []byte{'X', ' '}[i]
		offset, old, newByte, ok := markdown.ToggleTaskEdit(s, doc, wantLine, i == 1)
		if task.Line != wantLine || !ok || old != wantByte || src[offset] != old || task.MarkerSpan.End-offset != 1 ||
			newByte != []byte{' ', 'x'}[i] {
			t.Errorf("task %+v edit = %d, %q -> %q, %t", task, offset, old, newByte, ok)
		}
	}
	stale := text.NewSnapshot(text.Ref{Doc: ref.Doc, Revision: 2}, text.Markdown, "", src)
	if _, _, _, ok := markdown.ToggleTaskEdit(stale, doc, 8, false); ok {
		t.Error("stale revision accepted")
	}
	for _, block := range doc.Blocks {
		switch block.Kind {
		case markdown.CodeBlock:
			got := src[block.CodeSpan.Start:block.CodeSpan.End]
			if block.Language != "go" || !block.Fenced || got != "func main() {}\n" || block.Code != got {
				t.Errorf("code block = %+v, source code = %q", block, got)
			}
		case markdown.Table:
			if !slices.Equal(block.Align, []markdown.Alignment{markdown.AlignLeft, markdown.AlignCenter, markdown.AlignRight}) {
				t.Errorf("align = %v", block.Align)
			}
			row := block.Children[1]
			if got := src[row.SourceSpan.Start:row.SourceSpan.End]; got != "| \\| | *e* | b |" {
				t.Errorf("row source = %q", got)
			}
			in := row.Children[0].Inlines[0]
			if in.Text != "|" || src[in.SourceSpan.Start:in.SourceSpan.End] != "\\|" {
				t.Errorf("escaped table cell = %+v", in)
			}
		case markdown.Paragraph:
			if len(block.Inlines) != 1 || block.Inlines[0].Destination != "/local" {
				t.Errorf("reference link = %+v", block.Inlines)
			}
		}
	}
	index, ok := markdown.BlockForLine(doc, 8)
	line, back := markdown.LineForBlock(doc, index)
	if !ok || !back || line != 7 || doc.Blocks[index].Kind != markdown.Blockquote {
		t.Errorf("nested task scroll = %d, %d, %t, %t", index, line, ok, back)
	}
	if _, ok := markdown.BlockForLine(doc, 1); ok {
		t.Error("gap line has a block")
	}
	again, err := markdown.ParseMarkdown(t.Context(), stale)
	if err != nil || again.Blocks[0].ID != doc.Blocks[0].ID {
		t.Errorf("block ID changed at an unchanged anchor: %v", err)
	}
}

func TestMarkdownPartialAndCanceled(t *testing.T) {
	source := "head\n\n> ```text\n> 中文🙂\n> another"
	s := text.NewSnapshot(text.Ref{}, text.Markdown, "", source)
	doc, err := markdown.ParseMarkdown(t.Context(), s)
	if err != nil {
		t.Fatal(err)
	}
	block := doc.Blocks[1].Children[0]
	if block.Code != "中文🙂\nanother\n" || !strings.HasPrefix(source[block.CodeSpan.Start:], "中文🙂") ||
		block.CodeSpan.End != len(source) {
		t.Errorf("unclosed quoted fence = %+v", block)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := markdown.ParseMarkdown(ctx, s); !errors.Is(err, context.Canceled) {
		t.Errorf("canceled parse = %v", err)
	}
}

func FuzzMarkdownSourceSpans(f *testing.F) {
	f.Add("# 标题 #\n\n> - [X] 中文\n")
	f.Add("Setext🙂\n==\n\na | b\n--- | ---\na | \\|\n")
	f.Add("> ```lang\n> \tcode\n> ```\n")
	f.Fuzz(func(t *testing.T, raw string) {
		source, _ := text.NormalizeLineEndings([]byte(raw))
		s := text.NewSnapshot(text.Ref{}, text.Markdown, "", source)
		doc, err := markdown.ParseMarkdown(t.Context(), s)
		if err != nil {
			t.Fatal(err)
		}
		checkSpan := func(span text.Span) {
			t.Helper()
			if span.Start < 0 || span.End < span.Start || span.End > len(source) {
				t.Fatalf("invalid source span %+v for %q", span, source)
			}
		}
		var inlines func([]markdown.Inline)
		inlines = func(nodes []markdown.Inline) {
			for _, node := range nodes {
				checkSpan(node.SourceSpan)
				inlines(node.Children)
			}
		}
		var blocks func([]markdown.Block)
		blocks = func(nodes []markdown.Block) {
			for _, node := range nodes {
				checkSpan(node.SourceSpan)
				if node.Kind == markdown.CodeBlock {
					checkSpan(node.CodeSpan)
				}
				inlines(node.Inlines)
				blocks(node.Children)
			}
		}
		blocks(doc.Blocks)
		for _, task := range doc.Tasks {
			checkSpan(task.MarkerSpan)
			if task.MarkerSpan.End-task.MarkerSpan.Start != 1 {
				t.Errorf("task marker length = %+v", task.MarkerSpan)
			}
		}
	})
}
