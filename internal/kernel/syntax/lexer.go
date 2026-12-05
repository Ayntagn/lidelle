package syntax

import (
	"strings"
	"unicode"
	"unicode/utf8"

	"lidelle/internal/kernel/text"
)

// LineState carries open strings, comments, and tags between successive lines.
// Its zero value starts a new lexical stream.
type LineState struct {
	rule    delimiter
	depth   int
	inTag   bool
	tagName bool
}

// LexLine returns line-local UTF-8 ranges. Feed the returned state into the
// next line in the same language to resume an open multiline token.
func LexLine(language text.LanguageID, line string, state LineState) ([]Token, LineState) {
	return AppendLineTokens(nil, language, line, state)
}

// AppendLineTokens appends the line-local tokens and returns the next line's state.
func AppendLineTokens(tokens []Token, language text.LanguageID, line string, state LineState) ([]Token, LineState) {
	return lexLine(tokens, language, dialectFor(language), line, state)
}

func lexLine(tokens []Token, language text.LanguageID, config dialect, line string, state LineState) ([]Token, LineState) {
	i := 0
	if state.rule.close != "" {
		end, depth := scanDelimited(line, 0, state.rule, state.depth)
		if end != 0 {
			tokens = append(tokens, tokenAt(state.rule.kind, 0, end))
			i = end
		}
		state.depth = depth
		if depth != 0 {
			return tokens, state
		}
		state.rule = delimiter{}
	}
	for i < len(line) {
		start := i
		kind := TokenInvalid
		r, width := utf8.DecodeRuneInString(line[i:])
		if unicode.IsSpace(r) {
			i += width
			continue
		}
		rule := delimiterAt(language, config, line[i:], state.inTag)
		switch {
		case rule.close != "":
			kind = rule.kind
			i, state.depth = scanDelimited(line, i+len(rule.open), rule, 1)
			if state.depth > 0 {
				state.rule = rule
			}
		case isLineComment(language, config, line, i):
			kind, i = TokenComment, len(line)
		case language == text.TeX && (r == '\\' || r == '$'):
			kind, i = texToken(line, i)
		case config.markup && r == '<':
			kind, i = TokenPunctuation, i+1
			state.inTag, state.tagName = true, true
			if i < len(line) && strings.IndexByte("/!?", line[i]) >= 0 {
				i++
			}
		case config.markup && r == '>':
			kind, i = TokenPunctuation, i+1
			state.inTag, state.tagName = false, false
		case asciiDigit(line[i]) || (r == '.' && i+1 < len(line) && asciiDigit(line[i+1])):
			kind, i = TokenNumber, codeNumberEnd(line, i)
		case wordStart(r):
			i += width
			for i < len(line) {
				next, n := utf8.DecodeRuneInString(line[i:])
				if !wordStart(next) && !unicode.IsDigit(next) && !unicode.IsMark(next) {
					break
				}
				i += n
			}
			word := line[start:i]
			if config.foldCase {
				word = strings.ToLower(word)
			}
			kind = config.words[word]
			if kind == "" {
				kind = TokenIdentifier
			}
			if state.tagName {
				kind, state.tagName = TokenTag, false
			}
		case strings.ContainsRune("(){}[],;:.", r) && !strings.HasPrefix(line[i:], "::"):
			kind, i = TokenPunctuation, i+width
		default:
			kind, i = TokenOperator, i+width
			for _, operator := range operators {
				if strings.HasPrefix(line[start:], operator) {
					i = start + len(operator)
					break
				}
			}
		}
		tokens = append(tokens, tokenAt(kind, start, i))
	}
	return tokens, state
}

var operators = []string{
	">>>=", "===", "!==", "<<=", ">>=", "**=", "...", ">>>", "//=", "=>", "->", "::",
	":=", "==", "!=", "<=", ">=", "&&", "||", "+=", "-=", "*=", "/=", "%=", "++", "--",
	"<<", ">>", "**", "//", "??", "?.", "?=", "..", "&=", "|=", "^=",
}

func wordStart(r rune) bool { return r == '_' || r == '$' || unicode.IsLetter(r) }

func isLineComment(language text.LanguageID, config dialect, line string, at int) bool {
	for _, marker := range config.comments {
		if !strings.HasPrefix(line[at:], marker) {
			continue
		}
		if marker == "#" && at != 0 {
			switch language {
			case text.Shell:
				return strings.ContainsRune(" \t;|&()", rune(line[at-1]))
			case text.YAML:
				return line[at-1] == ' ' || line[at-1] == '\t'
			}
		}
		return true
	}
	return false
}

func delimiterAt(language text.LanguageID, config dialect, source string, inTag bool) delimiter {
	if rule := extendedDelimiter(language, source); rule.close != "" {
		return rule
	}
	if config.markup && inTag && (source[0] == '\'' || source[0] == '"') {
		return delimiter{open: source[:1], close: source[:1], kind: TokenString, multiline: true}
	}
	for _, rule := range config.delimiters {
		if strings.HasPrefix(source, rule.open) {
			// Rust lifetimes start with an apostrophe followed by an identifier.
			if language == text.Rust && rule.open == "'" && len(source) > 1 {
				r, width := utf8.DecodeRuneInString(source[1:])
				if wordStart(r) && (len(source) <= width+1 || source[width+1] != '\'') {
					return delimiter{}
				}
			}
			if rule.open == "'" && (language == text.Rust || language == text.C || language == text.CPP) {
				rule.kind = TokenRune
			}
			return rule
		}
	}
	return delimiter{}
}

func scanDelimited(line string, i int, rule delimiter, depth int) (int, int) {
	for i < len(line) {
		switch {
		case rule.escapes && line[i] == '\\':
			if i+1 == len(line) {
				return len(line), depth
			}
			i += 2
		case strings.HasPrefix(line[i:], rule.close):
			i += len(rule.close)
			if rule.doubled && strings.HasPrefix(line[i:], rule.close) {
				i += len(rule.close)
				continue
			}
			depth--
			if depth == 0 {
				return i, 0
			}
		case rule.nested && strings.HasPrefix(line[i:], rule.open):
			depth++
			i += len(rule.open)
		default:
			i++
		}
	}
	if !rule.multiline {
		depth = 0
	}
	return i, depth
}

func extendedDelimiter(language text.LanguageID, source string) delimiter {
	switch language {
	case text.Rust:
		for _, prefix := range []string{"br", "cr", "r"} {
			if rest, ok := strings.CutPrefix(source, prefix); ok {
				i := len(rest) - len(strings.TrimLeft(rest, "#"))
				if i < len(rest) && rest[i] == '"' {
					return delimiter{open: source[:len(prefix)+i+1], close: "\"" + rest[:i], kind: TokenRawString, multiline: true}
				}
			}
		}
	case text.Swift:
		if source[0] == '#' {
			i := len(source) - len(strings.TrimLeft(source, "#"))
			if i < len(source) && source[i] == '"' {
				count := 1
				if strings.HasPrefix(source[i:], "\"\"\"") {
					count = 3
				}
				return delimiter{open: source[:i+count], close: source[i:i+count] + source[:i], kind: TokenRawString, multiline: count == 3}
			}
		}
	case text.Python:
		i := 0
		for i < len(source) && i < 2 && strings.IndexByte("rRbBuUfF", source[i]) >= 0 {
			i++
		}
		if i > 0 && i < len(source) && (source[i] == '"' || source[i] == '\'') {
			kind, count := TokenString, 1
			if strings.ContainsAny(source[:i], "rR") {
				kind = TokenRawString
			}
			if i+2 < len(source) && source[i] == source[i+1] && source[i] == source[i+2] {
				count = 3
			}
			return delimiter{open: source[:i+count], close: source[i : i+count], kind: kind, multiline: count == 3, escapes: true}
		}
	case text.CPP:
		for _, prefix := range []string{"R\"", "u8R\"", "uR\"", "UR\"", "LR\""} {
			if rest, ok := strings.CutPrefix(source, prefix); ok {
				i := strings.IndexByte(rest[:min(len(rest), 17)], '(')
				if i >= 0 && !strings.ContainsAny(rest[:i], " \\)\t") {
					return delimiter{open: source[:len(prefix)+i+1], close: ")" + rest[:i] + "\"", kind: TokenRawString, multiline: true}
				}
			}
		}
	case text.SQL:
		if source[0] == '$' {
			i := 1
			for i < len(source) && (asciiLetter(source[i]) || source[i] == '_' || (i > 1 && asciiDigit(source[i]))) {
				i++
			}
			if i < len(source) && source[i] == '$' {
				return delimiter{open: source[:i+1], close: source[:i+1], kind: TokenRawString, multiline: true}
			}
		}
	}
	return delimiter{}
}

func codeNumberEnd(source string, i int) int {
	base, exponent := byte(10), "eE"
	if i+1 < len(source) && source[i] == '0' {
		switch source[i+1] {
		case 'x', 'X':
			base, exponent = 16, "pP"
		case 'b', 'B':
			base, exponent = 2, ""
		case 'o', 'O':
			base, exponent = 8, ""
		}
		if base != 10 {
			i += 2
		}
	}
	dot := false
	for i < len(source) {
		b := source[i]
		switch {
		case asciiDigit(b), b == '_', base == 16 && strings.IndexByte("abcdefABCDEF", b) >= 0:
			i++
		case b == '.' && !dot && !strings.HasPrefix(source[i:], ".."):
			i++
			dot = true
		case strings.IndexByte(exponent, b) >= 0:
			i++
			if i < len(source) && (source[i] == '+' || source[i] == '-') {
				i++
			}
			for i < len(source) && (asciiDigit(source[i]) || source[i] == '_') {
				i++
			}
			return i
		default:
			return i
		}
	}
	return i
}

func texToken(line string, at int) (TokenKind, int) {
	if line[at] == '$' {
		if strings.HasPrefix(line[at:], "$$") {
			return TokenMath, at + 2
		}
		return TokenMath, at + 1
	}
	i := at + 1
	if i == len(line) {
		return TokenCommand, i
	}
	if strings.IndexByte("()[]", line[i]) >= 0 {
		return TokenMath, i + 1
	}
	for i < len(line) && (asciiLetter(line[i]) || line[i] == '@') {
		i++
	}
	if i == at+1 {
		_, width := utf8.DecodeRuneInString(line[i:])
		i += width
	}
	return TokenCommand, i
}
