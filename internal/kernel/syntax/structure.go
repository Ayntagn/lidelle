package syntax

import (
	"cmp"
	"slices"

	"lidelle/internal/kernel/text"
)

// collectBrackets recovers after a missing delimiter by discarding only the
// unclosed openers inside the corresponding pair. It ignores opaque tokens.
func collectBrackets(source string, tokens []Token) []BracketPair {
	type opener struct {
		span text.Span
		kind int
		prev int
	}
	last := [7]int{-1, -1, -1, -1, -1, -1, -1}
	var stack []opener
	var pairs []BracketPair
	for _, t := range tokens {
		if t.Kind != TokenPunctuation && t.Kind != TokenMath {
			continue
		}
		var kind int
		open := false
		switch source[t.Span.Start:t.Span.End] {
		case "(", ")":
			kind, open = 0, source[t.Span.Start] == '('
		case "[", "]":
			kind, open = 1, source[t.Span.Start] == '['
		case "{", "}":
			kind, open = 2, source[t.Span.Start] == '{'
		case `\(`, `\)`:
			kind, open = 3, source[t.Span.Start+1] == '('
		case `\[`, `\]`:
			kind, open = 4, source[t.Span.Start+1] == '['
		case "$":
			kind, open = 5, last[5] == -1
		case "$$":
			kind, open = 6, last[6] == -1
		default:
			continue
		}
		if open {
			stack = append(stack, opener{t.Span, kind, last[kind]})
			last[kind] = len(stack) - 1
			continue
		}
		index := last[kind]
		if index < 0 {
			continue
		}
		pairs = append(pairs, BracketPair{Open: stack[index].span, Close: t.Span})
		for i := len(stack) - 1; i >= index; i-- {
			last[stack[i].kind] = stack[i].prev
		}
		stack = stack[:index]
	}
	slices.SortFunc(pairs, func(x, y BracketPair) int { return cmp.Compare(x.Open.Start, y.Open.Start) })
	return pairs
}

// FindMatchingBracket accepts a byte on either delimiter, or a caret just
// after a delimiter when there is no delimiter at the caret itself.
func FindMatchingBracket(a Analysis, offset int) (BracketPair, bool) {
	var previous BracketPair
	foundPrevious := false
	for _, pair := range a.Brackets {
		if pair.Open.Contains(offset) || pair.Close.Contains(offset) {
			return pair, true
		}
		if pair.Open.End == offset || pair.Close.End == offset {
			previous, foundPrevious = pair, true
		}
	}
	return previous, foundPrevious
}

// EnclosingSpans returns strict enclosing ranges from shortest to longest.
func EnclosingSpans(a Analysis, span text.Span) []text.Span {
	if span.Start < 0 || span.End < span.Start {
		return nil
	}
	var available []text.Span
	add := func(candidate text.Span) {
		if candidate != span && candidate.Encloses(span) &&
			(span.Start != span.End || candidate.Contains(span.Start)) {
			available = append(available, candidate)
		}
	}
	for _, t := range a.Tokens {
		add(t.Span)
	}
	for _, pair := range a.Brackets {
		add(text.Span{Start: pair.Open.End, End: pair.Close.Start})
		add(text.Span{Start: pair.Open.Start, End: pair.Close.End})
	}
	var walk func([]Symbol)
	walk = func(symbols []Symbol) {
		for _, symbol := range symbols {
			if symbol.Span.Encloses(span) {
				add(symbol.SelectionSpan)
				add(symbol.Span)
				walk(symbol.Children)
			}
		}
	}
	walk(a.Symbols)
	slices.SortFunc(available, func(x, y text.Span) int {
		return cmp.Or(cmp.Compare(x.End-x.Start, y.End-y.Start), cmp.Compare(x.Start, y.Start))
	})
	return slices.Compact(available)
}

// SymbolAt returns the breadcrumb path from outermost to innermost.
func SymbolAt(a Analysis, offset int) []Symbol {
	var path []Symbol
	for level := a.Symbols; len(level) > 0; {
		index := -1
		for i, symbol := range level {
			if !symbol.Span.Contains(offset) {
				continue
			}
			if symbol.SelectionSpan.Contains(offset) {
				index = i
				break
			}
			if index < 0 || symbol.Span.End-symbol.Span.Start < level[index].Span.End-level[index].Span.Start {
				index = i
			}
		}
		if index < 0 {
			break
		}
		path = append(path, level[index])
		level = level[index].Children
	}
	return path
}
