package syntax

import (
	"context"
	"encoding/json"
	"strings"
	"unicode/utf8"

	"lidelle/internal/kernel/text"
)

func analyzeJSON(ctx context.Context, s text.Snapshot, a *Analysis) {
	source := s.Text()
	a.Tokens = lexJSON(ctx, source)
	if ctx.Err() != nil {
		return
	}
	a.Symbols = jsonSymbols(source, a.Tokens)
	a.Brackets = collectBrackets(source, a.Tokens)
	for _, pair := range a.Brackets {
		addFold(s, a, text.Span{Start: pair.Open.Start, End: pair.Close.End}, FoldCollection)
	}
	var value json.RawMessage
	if err := json.Unmarshal([]byte(source), &value); err != nil {
		fault, ok := err.(*json.SyntaxError)
		if ok {
			at := int(fault.Offset) - 1
			if fault.Error() == "unexpected end of JSON input" {
				at = len(source)
			}
			a.Diagnostics = append(a.Diagnostics, Diagnostic{
				Code: "json.syntax", Source: "json", Severity: SeverityError, Message: fault.Error(),
				Span: sourcePoint(source, at),
			})
		}
	}
}

func lexJSON(ctx context.Context, source string) []Token {
	var tokens []Token
	checkAt := 0
	for i := 0; i < len(source); {
		if i >= checkAt {
			if ctx.Err() != nil {
				break
			}
			checkAt = i + 1024
		}
		start := i
		kind := TokenInvalid
		switch b := source[i]; {
		case b == ' ' || b == '\n' || b == '\t' || b == '\r':
			i++
			continue
		case strings.IndexByte("{}[],:", b) >= 0:
			kind, i = TokenPunctuation, i+1
		case b == '"':
			kind, i = TokenString, jsonStringEnd(source, i)
		case b == '-' || asciiDigit(b):
			kind, i = TokenNumber, jsonNumberEnd(source, i)
		case asciiLetter(b):
			i++
			for i < len(source) && asciiLetter(source[i]) {
				i++
			}
			switch source[start:i] {
			case "true", "false":
				kind = TokenBool
			case "null":
				kind = TokenNull
			}
		default:
			_, width := utf8.DecodeRuneInString(source[i:])
			i += width
		}
		tokens = append(tokens, tokenAt(kind, start, i))
	}
	return tokens
}

func jsonStringEnd(source string, start int) int {
	escape := false
	for i := start + 1; i < len(source); i++ {
		switch {
		case source[i] == '\n' || source[i] == '\r':
			return i
		case escape:
			escape = false
		case source[i] == '\\':
			escape = true
		case source[i] == '"':
			return i + 1
		}
	}
	return len(source)
}

func jsonNumberEnd(source string, i int) int {
	if source[i] == '-' {
		i++
	}
	for i < len(source) && asciiDigit(source[i]) {
		i++
	}
	if i < len(source) && source[i] == '.' {
		i++
		for i < len(source) && asciiDigit(source[i]) {
			i++
		}
	}
	if i < len(source) && (source[i] == 'e' || source[i] == 'E') {
		i++
		if i < len(source) && (source[i] == '+' || source[i] == '-') {
			i++
		}
		for i < len(source) && asciiDigit(source[i]) {
			i++
		}
	}
	return i
}

type jsonFrame struct {
	close   string
	wantKey bool
	pending *Symbol
	owner   *Symbol
	symbols *[]Symbol
}

func jsonSymbols(source string, tokens []Token) []Symbol {
	var symbols []Symbol
	stack := []jsonFrame{{symbols: &symbols}}
	for i := range tokens {
		t := &tokens[i]
		word := source[t.Span.Start:t.Span.End]
		frame := &stack[len(stack)-1]
		if t.Kind == TokenPunctuation {
			switch word {
			case "{", "[":
				child := jsonFrame{close: "]", symbols: frame.symbols, owner: frame.pending, wantKey: word == "{"}
				if child.wantKey {
					child.close = "}"
				}
				if child.owner != nil {
					child.symbols = &child.owner.Children
					frame.pending = nil
				}
				stack = append(stack, child)
			case "}", "]":
				if frame.close == word {
					stack = closeJSONFrame(stack, t.Span.End)
				}
			case ",":
				frame.pending, frame.wantKey = nil, frame.close == "}"
			case ":":
				if frame.pending != nil {
					frame.pending.Span.End = t.Span.End
				}
			}
			continue
		}
		followedByColon := i+1 < len(tokens) && source[tokens[i+1].Span.Start:tokens[i+1].Span.End] == ":"
		if t.Kind == TokenString && frame.close == "}" && (frame.wantKey || (frame.pending == nil && followedByColon)) {
			t.Kind = TokenKey
			var name string
			if err := json.Unmarshal([]byte(word), &name); err != nil {
				name = strings.TrimSuffix(word[1:], "\"")
			}
			*frame.symbols = append(*frame.symbols, Symbol{Name: name, Kind: SymbolProperty,
				Span: t.Span, SelectionSpan: t.Span})
			frame.pending, frame.wantKey = &(*frame.symbols)[len(*frame.symbols)-1], false
		} else if frame.pending != nil {
			frame.pending.Span.End = t.Span.End
			frame.pending = nil
		}
	}
	for len(stack) > 1 {
		stack = closeJSONFrame(stack, len(source))
	}
	return symbols
}

func closeJSONFrame(stack []jsonFrame, end int) []jsonFrame {
	if owner := stack[len(stack)-1].owner; owner != nil {
		owner.Span.End = end
	}
	return stack[:len(stack)-1]
}

func asciiDigit(b byte) bool  { return b >= '0' && b <= '9' }
func asciiLetter(b byte) bool { return b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' }
