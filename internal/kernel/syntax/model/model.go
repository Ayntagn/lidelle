// Package model contains the syntax data shared by independent kernel parsers.
package model

import "lidelle/internal/kernel/text"

type SymbolKind string

const (
	SymbolPackage   SymbolKind = "package"
	SymbolImports   SymbolKind = "imports"
	SymbolImport    SymbolKind = "import"
	SymbolFunction  SymbolKind = "function"
	SymbolMethod    SymbolKind = "method"
	SymbolType      SymbolKind = "type"
	SymbolStruct    SymbolKind = "struct"
	SymbolInterface SymbolKind = "interface"
	SymbolField     SymbolKind = "field"
	SymbolVariable  SymbolKind = "variable"
	SymbolConstant  SymbolKind = "constant"
	SymbolProperty  SymbolKind = "property"
	SymbolClass     SymbolKind = "class"
	SymbolHeading   SymbolKind = "heading"
	SymbolSection   SymbolKind = "section"
)

type Symbol struct {
	Name, Detail        string
	Kind                SymbolKind
	Span, SelectionSpan text.Span
	Children            []Symbol
}

type Severity string

const (
	SeverityError   Severity = "error"
	SeverityWarning Severity = "warning"
	SeverityInfo    Severity = "info"
)

type Diagnostic struct {
	Code, Source, Message string
	Severity              Severity
	Span                  text.Span
}

type Section struct {
	Level int
	Symbol
}

// SectionSymbols gives each heading the scope up to the next heading of equal
// or lower level, and nests deeper headings inside the enclosing section.
func SectionSymbols(sections []Section, end int) []Symbol {
	type frame struct {
		level int
		node  *Symbol
	}
	var roots []Symbol
	var stack []frame
	for _, section := range sections {
		for len(stack) != 0 && stack[len(stack)-1].level >= section.Level {
			stack[len(stack)-1].node.Span.End = section.Span.Start
			stack = stack[:len(stack)-1]
		}
		items := &roots
		if len(stack) != 0 {
			items = &stack[len(stack)-1].node.Children
		}
		section.Span.End = end
		*items = append(*items, section.Symbol)
		stack = append(stack, frame{section.Level, &(*items)[len(*items)-1]})
	}
	return roots
}
