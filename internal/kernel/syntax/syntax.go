// Package syntax analyzes normalized source independently of the editor.
package syntax

import (
	"cmp"
	"context"
	"go/ast"
	"go/token"
	"slices"
	"unicode/utf8"

	"lidelle/internal/kernel/markdown"
	"lidelle/internal/kernel/syntax/model"
	"lidelle/internal/kernel/text"
)

type TokenKind string

const (
	TokenInvalid     TokenKind = "invalid"
	TokenKeyword     TokenKind = "keyword"
	TokenBuiltinType TokenKind = "builtin-type"
	TokenIdentifier  TokenKind = "identifier"
	TokenNumber      TokenKind = "number"
	TokenString      TokenKind = "string"
	TokenRawString   TokenKind = "raw-string"
	TokenRune        TokenKind = "rune"
	TokenComment     TokenKind = "comment"
	TokenOperator    TokenKind = "operator"
	TokenPunctuation TokenKind = "punctuation"
	TokenKey         TokenKind = "key"
	TokenBool        TokenKind = "bool"
	TokenNull        TokenKind = "null"
	TokenCommand     TokenKind = "command"
	TokenMath        TokenKind = "math"
	TokenTag         TokenKind = "tag"
)

type Token struct {
	Kind TokenKind
	Span text.Span
}

type SymbolKind = model.SymbolKind
type Symbol = model.Symbol

const (
	SymbolPackage   = model.SymbolPackage
	SymbolImports   = model.SymbolImports
	SymbolImport    = model.SymbolImport
	SymbolFunction  = model.SymbolFunction
	SymbolMethod    = model.SymbolMethod
	SymbolType      = model.SymbolType
	SymbolStruct    = model.SymbolStruct
	SymbolInterface = model.SymbolInterface
	SymbolField     = model.SymbolField
	SymbolVariable  = model.SymbolVariable
	SymbolConstant  = model.SymbolConstant
	SymbolProperty  = model.SymbolProperty
	SymbolClass     = model.SymbolClass
	SymbolHeading   = model.SymbolHeading
	SymbolSection   = model.SymbolSection
)

type FoldKind string

const (
	FoldBlock      FoldKind = "block"
	FoldImports    FoldKind = "imports"
	FoldComment    FoldKind = "comment"
	FoldCollection FoldKind = "collection"
	FoldIndent     FoldKind = "indent"
	FoldString     FoldKind = "string"
	FoldSection    FoldKind = "section"
)

// FoldRange contains inclusive, zero-based source lines.
type FoldRange struct {
	StartLine, EndLine int
	Kind               FoldKind
}

type BracketPair struct{ Open, Close text.Span }

type Severity = model.Severity
type Diagnostic = model.Diagnostic

const (
	SeverityError   = model.SeverityError
	SeverityWarning = model.SeverityWarning
	SeverityInfo    = model.SeverityInfo
)

// GoTree exposes the standard library's partial tree and physical byte positions.
type GoTree struct {
	File      *ast.File
	Positions *token.File
}

type Analysis struct {
	Ref         text.Ref
	Language    text.LanguageID
	Tokens      []Token
	Symbols     []Symbol
	Folds       []FoldRange
	Brackets    []BracketPair
	Diagnostics []Diagnostic
	GoAST       *GoTree
	Markdown    *markdown.Document
}

func Analyze(ctx context.Context, s text.Snapshot) (Analysis, error) {
	if err := ctx.Err(); err != nil {
		return Analysis{}, err
	}
	a := Analysis{Ref: s.Ref(), Language: s.Language()}
	switch s.Language() {
	case text.Go:
		analyzeGo(ctx, s, &a)
	case text.JSON:
		analyzeJSON(ctx, s, &a)
	case text.Markdown:
		doc, err := markdown.ParseMarkdown(ctx, s)
		if err != nil {
			return Analysis{}, err
		}
		a.Markdown = &doc
		a.Symbols = doc.Symbols
		addMarkdownFolds(&a, doc.Blocks)
		addSectionFolds(s, &a, a.Symbols)
	case text.Plaintext, text.PDF, text.Image, text.CSV, text.TSV:
	default:
		analyzeCode(ctx, s, &a)
	}
	if err := ctx.Err(); err != nil {
		return Analysis{}, err
	}
	slices.SortFunc(a.Folds, func(x, y FoldRange) int {
		return cmp.Or(cmp.Compare(x.StartLine, y.StartLine), cmp.Compare(y.EndLine, x.EndLine), cmp.Compare(x.Kind, y.Kind))
	})
	a.Folds = slices.Compact(a.Folds)
	return a, nil
}

func addMarkdownFolds(a *Analysis, blocks []markdown.Block) {
	for _, b := range blocks {
		if b.EndLine > b.StartLine {
			a.Folds = append(a.Folds, FoldRange{StartLine: b.StartLine, EndLine: b.EndLine, Kind: FoldBlock})
		}
		addMarkdownFolds(a, b.Children)
	}
}

func addSectionFolds(s text.Snapshot, a *Analysis, symbols []Symbol) {
	for _, symbol := range symbols {
		addFold(s, a, symbol.Span, FoldSection)
		addSectionFolds(s, a, symbol.Children)
	}
}

func addFold(s text.Snapshot, a *Analysis, span text.Span, kind FoldKind) {
	if span.Start < 0 || span.End > len(s.Text()) || span.End <= span.Start {
		return
	}
	end := span.End
	if s.Text()[end-1] == '\n' {
		end--
	}
	startPos, startErr := s.Position(span.Start, text.UTF8)
	endPos, endErr := s.Position(end, text.UTF8)
	if startErr == nil && endErr == nil && startPos.Line < endPos.Line {
		a.Folds = append(a.Folds, FoldRange{StartLine: startPos.Line, EndLine: endPos.Line, Kind: kind})
	}
}

func sourcePoint(source string, offset int) text.Span {
	offset = max(0, min(offset, len(source)))
	if offset == len(source) {
		return text.Span{Start: offset, End: offset}
	}
	start := offset
	for start > 0 && offset-start < utf8.UTFMax-1 && !utf8.RuneStart(source[start]) {
		start--
	}
	_, width := utf8.DecodeRuneInString(source[start:])
	if start+width <= offset {
		return text.Span{Start: offset, End: offset + 1}
	}
	return text.Span{Start: start, End: start + width}
}

func tokenAt(kind TokenKind, start, end int) Token {
	return Token{Kind: kind, Span: text.Span{Start: start, End: end}}
}
