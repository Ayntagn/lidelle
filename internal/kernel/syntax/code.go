package syntax

import (
	"context"
	"sort"
	"strings"

	"lidelle/internal/kernel/syntax/model"
	"lidelle/internal/kernel/text"
)

type indentation struct{ line, width int }

func analyzeCode(ctx context.Context, s text.Snapshot, a *Analysis) {
	language, source := s.Language(), s.Text()
	config := dialectFor(language)
	var state LineState
	var indents []indentation
	for line := 0; line < s.LineCount(); line++ {
		if ctx.Err() != nil {
			return
		}
		span, _ := s.LineSpan(line)
		content := source[span.Start:span.End]
		carry := state.rule.close != ""
		var fragments []Token
		fragments, state = lexLine(nil, language, config, content, state)
		if carry {
			previous := &a.Tokens[len(a.Tokens)-1]
			end := span.End
			if len(fragments) != 0 {
				end = span.Start + fragments[0].Span.End
				fragments = fragments[1:]
			}
			previous.Span.End = end
		}
		hasCode := false
		for _, fragment := range fragments {
			fragment.Span.Start += span.Start
			fragment.Span.End += span.Start
			a.Tokens = append(a.Tokens, fragment)
			hasCode = hasCode || fragment.Kind != TokenComment
		}
		if hasCode {
			indents = append(indents, indentation{line, indentWidth(content)})
		}
	}
	for _, token := range a.Tokens {
		switch token.Kind {
		case TokenComment:
			addFold(s, a, token.Span, FoldComment)
		case TokenString, TokenRawString:
			addFold(s, a, token.Span, FoldString)
		}
	}
	a.Brackets = collectBrackets(source, a.Tokens)
	for _, pair := range a.Brackets {
		addFold(s, a, text.Span{Start: pair.Open.Start, End: pair.Close.End}, FoldBlock)
	}
	indentFolds := indentationFolds(indents)
	a.Folds = append(a.Folds, indentFolds...)
	if language == text.TeX {
		a.Symbols = texSymbols(s, a.Tokens, a.Brackets)
		addSectionFolds(s, a, a.Symbols)
	} else {
		a.Symbols = codeSymbols(s, a.Tokens, a.Brackets, indentFolds)
	}
}

func indentWidth(line string) int {
	width := 0
	for i := 0; i < len(line); i++ {
		switch line[i] {
		case ' ':
			width++
		case '\t':
			width += 4 - width%4
		default:
			return width
		}
	}
	return width
}

func indentationFolds(lines []indentation) []FoldRange {
	var folds []FoldRange
	var stack []indentation
	for i := 1; i < len(lines); i++ {
		current, previous := lines[i], lines[i-1]
		for len(stack) > 0 && stack[len(stack)-1].width > current.width {
			folds = append(folds, FoldRange{StartLine: stack[len(stack)-1].line, EndLine: previous.line, Kind: FoldIndent})
			stack = stack[:len(stack)-1]
		}
		if current.width > previous.width {
			stack = append(stack, indentation{line: previous.line, width: current.width})
		}
	}
	for _, open := range stack {
		folds = append(folds, FoldRange{StartLine: open.line, EndLine: lines[len(lines)-1].line, Kind: FoldIndent})
	}
	return folds
}

var declarationKinds = map[string]SymbolKind{
	"def": SymbolFunction, "func": SymbolFunction, "fn": SymbolFunction, "function": SymbolFunction,
	"type": SymbolType, "typealias": SymbolType, "enum": SymbolType, "union": SymbolType,
	"struct": SymbolStruct, "class": SymbolClass, "actor": SymbolClass,
	"protocol": SymbolInterface, "interface": SymbolInterface, "trait": SymbolInterface,
	"let": SymbolVariable, "var": SymbolVariable, "const": SymbolConstant, "static": SymbolVariable,
}

func codeSymbols(s text.Snapshot, tokens []Token, brackets []BracketPair, indentFolds []FoldRange) []Symbol {
	source := s.Text()
	var roots []Symbol
	var stack []*Symbol
	ends := make(map[int]int, len(indentFolds))
	for _, fold := range indentFolds {
		span, _ := s.LineSpan(fold.EndLine)
		ends[fold.StartLine] = max(ends[fold.StartLine], span.End)
	}
	pairs := bracketEnds(brackets)
	for i, token := range tokens {
		if token.Kind != TokenKeyword {
			continue
		}
		kind, ok := declarationKinds[source[token.Span.Start:token.Span.End]]
		if !ok {
			continue
		}
		next := i + 1
		if next < len(tokens) {
			prefix := source[tokens[next].Span.Start:tokens[next].Span.End]
			if prefix == "mut" || prefix == "*" {
				next++
			}
		}
		if next >= len(tokens) || tokens[next].Kind != TokenIdentifier {
			continue
		}
		name := tokens[next].Span
		p, err := s.Position(token.Span.Start, text.UTF8)
		if err != nil {
			continue
		}
		line, _ := s.LineSpan(p.Line)
		if name.Start > line.End {
			continue
		}
		end := max(line.End, ends[p.Line])
		// Braces on the declaration line provide the scope in brace languages.
		for j := next + 1; j < len(tokens) && tokens[j].Span.Start < line.End; j++ {
			span := tokens[j].Span
			if tokens[j].Kind != TokenPunctuation {
				continue
			}
			if source[span.Start] == ';' {
				end = span.End
				break
			}
			if source[span.Start] == '{' && pairs[span.Start].End > span.End {
				end = max(span.End, pairs[span.Start].End)
				break
			}
		}
		for len(stack) > 0 && (stack[len(stack)-1].Span.End < end || stack[len(stack)-1].Span.End <= token.Span.Start) {
			stack = stack[:len(stack)-1]
		}
		siblings := &roots
		if len(stack) > 0 {
			siblings = &stack[len(stack)-1].Children
		}
		*siblings = append(*siblings, Symbol{
			Name: source[name.Start:name.End], Kind: kind,
			Span: text.Span{Start: token.Span.Start, End: end}, SelectionSpan: name,
		})
		stack = append(stack, &(*siblings)[len(*siblings)-1])
	}
	return roots
}

func bracketEnds(pairs []BracketPair) map[int]text.Span {
	ends := make(map[int]text.Span, len(pairs))
	for _, pair := range pairs {
		ends[pair.Open.Start] = pair.Close
	}
	return ends
}

var texLevels = map[string]int{
	`\part`: 1, `\chapter`: 2, `\section`: 3, `\subsection`: 4, `\subsubsection`: 5,
	`\paragraph`: 6, `\subparagraph`: 7,
}

func texSymbols(s text.Snapshot, tokens []Token, pairs []BracketPair) []Symbol {
	source := s.Text()
	ends := bracketEnds(pairs)
	var sections []model.Section
	for i, token := range tokens {
		if token.Kind != TokenCommand {
			continue
		}
		command := source[token.Span.Start:token.Span.End]
		level := texLevels[command]
		if level == 0 {
			continue
		}
		at := i + 1
		if at < len(tokens) && source[tokens[at].Span.Start:tokens[at].Span.End] == "*" {
			at++
		}
		if at < len(tokens) && source[tokens[at].Span.Start:tokens[at].Span.End] == "[" {
			if close, ok := ends[tokens[at].Span.Start]; ok {
				at = sort.Search(len(tokens), func(i int) bool { return tokens[i].Span.Start >= close.End })
			}
		}
		if at >= len(tokens) || source[tokens[at].Span.Start:tokens[at].Span.End] != "{" {
			continue
		}
		start := tokens[at].Span.End
		end, extent := 0, 0
		if close, ok := ends[tokens[at].Span.Start]; ok {
			end, extent = close.Start, close.End
		} else {
			p, _ := s.Position(start, text.UTF8)
			line, _ := s.LineSpan(p.Line)
			end, extent = line.End, line.End
		}
		rawTitle := source[start:end]
		title := strings.TrimSpace(rawTitle)
		if title == "" {
			continue
		}
		start += strings.Index(rawTitle, title)
		sections = append(sections, model.Section{Level: level, Symbol: Symbol{
			Name: title, Detail: command, Kind: SymbolSection, Span: text.Span{Start: token.Span.Start, End: extent},
			SelectionSpan: text.Span{Start: start, End: start + len(title)},
		}})
	}
	return model.SectionSymbols(sections, len(source))
}
