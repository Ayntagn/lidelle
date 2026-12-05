package syntax

import (
	"cmp"
	"context"
	"go/ast"
	"go/parser"
	"go/scanner"
	"go/token"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"lidelle/internal/kernel/text"
)

func analyzeGo(ctx context.Context, s text.Snapshot, a *Analysis) {
	source := s.Text()
	seen := make(map[Diagnostic]bool)
	addError := func(pos token.Position, message string) {
		d := Diagnostic{Code: "go.syntax", Source: "go", Severity: SeverityError, Message: message, Span: sourcePoint(source, pos.Offset)}
		if !seen[d] {
			seen[d] = true
			a.Diagnostics = append(a.Diagnostics, d)
		}
	}
	var lexer scanner.Scanner
	lexFile := token.NewFileSet().AddFile(s.URI(), -1, len(source))
	lexer.Init(lexFile, []byte(source), addError, scanner.ScanComments)
	for count := 0; ; count++ {
		if count%256 == 0 && ctx.Err() != nil {
			return
		}
		pos, tok, lit := lexer.Scan()
		if tok == token.EOF {
			break
		}
		if tok == token.SEMICOLON && lit == "\n" {
			continue
		}
		kind := goTokenKind(tok, lit)
		start := lexFile.Offset(pos)
		if lit == "" {
			lit = tok.String()
		}
		width := len(lit)
		if tok == token.ILLEGAL {
			// The scanner's literal re-encodes malformed bytes as U+FFFD.
			_, width = utf8.DecodeRuneInString(source[start:])
		}
		end := min(len(source), start+width)
		a.Tokens = append(a.Tokens, tokenAt(kind, start, end))
		if kind == TokenComment {
			addFold(s, a, text.Span{Start: start, End: end}, FoldComment)
		}
	}
	a.Brackets = collectBrackets(source, a.Tokens)
	for _, pair := range a.Brackets {
		if source[pair.Open.Start] == '{' {
			addFold(s, a, text.Span{Start: pair.Open.Start, End: pair.Close.End}, FoldBlock)
		}
	}
	if ctx.Err() != nil {
		return
	}
	positions := token.NewFileSet()
	file, err := parser.ParseFile(positions, s.URI(), source, parser.ParseComments|parser.SkipObjectResolution|parser.AllErrors)
	if faults, ok := err.(scanner.ErrorList); ok {
		for _, fault := range faults {
			addError(fault.Pos, fault.Msg)
		}
	}
	slices.SortFunc(a.Diagnostics, func(x, y Diagnostic) int {
		return cmp.Or(cmp.Compare(x.Span.Start, y.Span.Start), cmp.Compare(x.Message, y.Message))
	})
	if file == nil {
		return
	}
	physical := positions.File(file.FileStart)
	a.GoAST = &GoTree{File: file, Positions: physical}
	if physical == nil {
		return
	}
	p := goProjection{file: physical, source: source}
	if file.Package.IsValid() && file.Name != nil {
		a.Symbols = append(a.Symbols, p.named(SymbolPackage, file.Name, file.Package, file.Name.End(), ""))
	}
	for _, decl := range file.Decls {
		switch d := decl.(type) {
		case *ast.GenDecl:
			a.Symbols = append(a.Symbols, p.declaration(d)...)
			if d.Tok == token.IMPORT && d.Lparen.IsValid() && d.Rparen.IsValid() {
				addFold(s, a, p.span(d.TokPos, d.End()), FoldImports)
			}
		case *ast.FuncDecl:
			if d.Name != nil {
				a.Symbols = append(a.Symbols, p.function(d))
			}
		}
	}
	for _, group := range file.Comments {
		if len(group.List) > 1 {
			addFold(s, a, p.span(group.Pos(), group.End()), FoldComment)
		}
	}
}

func goTokenKind(tok token.Token, literal string) TokenKind {
	if tok.IsKeyword() {
		return TokenKeyword
	}
	switch tok {
	case token.IDENT:
		switch literal {
		case "any", "bool", "byte", "comparable", "complex64", "complex128", "error", "float32", "float64",
			"int", "int8", "int16", "int32", "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr":
			return TokenBuiltinType
		case "true", "false":
			return TokenBool
		case "nil":
			return TokenNull
		}
		return TokenIdentifier
	case token.INT, token.FLOAT, token.IMAG:
		return TokenNumber
	case token.STRING:
		if strings.HasPrefix(literal, "`") {
			return TokenRawString
		}
		return TokenString
	case token.CHAR:
		return TokenRune
	case token.COMMENT:
		return TokenComment
	case token.LPAREN, token.RPAREN, token.LBRACK, token.RBRACK, token.LBRACE, token.RBRACE,
		token.COMMA, token.PERIOD, token.SEMICOLON, token.COLON, token.ELLIPSIS:
		return TokenPunctuation
	case token.ILLEGAL:
		return TokenInvalid
	default:
		return TokenOperator
	}
}

type goProjection struct {
	file   *token.File
	source string
}

func (p goProjection) span(start, end token.Pos) text.Span {
	from := p.file.Offset(start)
	return text.Span{Start: from, End: max(from, p.file.Offset(end))}
}

func (p goProjection) snippet(node ast.Node) string {
	span := p.span(node.Pos(), node.End())
	return strings.TrimSpace(p.source[span.Start:span.End])
}

func (p goProjection) named(kind SymbolKind, id *ast.Ident, start, end token.Pos, detail string) Symbol {
	selection := p.span(id.Pos(), id.End())
	span := p.span(start, end)
	span.Start = min(span.Start, selection.Start)
	span.End = max(span.End, selection.End)
	return Symbol{Name: id.Name, Detail: detail, Kind: kind, Span: span, SelectionSpan: selection}
}

func (p goProjection) function(decl *ast.FuncDecl) Symbol {
	kind, detail := SymbolFunction, ""
	if decl.Recv != nil {
		kind, detail = SymbolMethod, p.snippet(decl.Recv)
	}
	s := p.named(kind, decl.Name, decl.Pos(), decl.End(), detail)
	if decl.Body != nil {
		ast.Inspect(decl.Body, func(node ast.Node) bool {
			if stmt, ok := node.(*ast.DeclStmt); ok {
				if gen, ok := stmt.Decl.(*ast.GenDecl); ok {
					s.Children = append(s.Children, p.declaration(gen)...)
				}
				return false
			}
			return true
		})
	}
	return s
}

func (p goProjection) declaration(decl *ast.GenDecl) []Symbol {
	var symbols []Symbol
	for _, spec := range decl.Specs {
		start := spec.Pos()
		if !decl.Lparen.IsValid() {
			start = decl.TokPos
		}
		switch node := spec.(type) {
		case *ast.ImportSpec:
			if node.Path == nil {
				continue
			}
			selection := p.span(node.Path.Pos(), node.Path.End())
			name, err := strconv.Unquote(node.Path.Value)
			if err != nil {
				name = node.Path.Value
			}
			detail := ""
			if node.Name != nil {
				detail = node.Name.Name
			}
			symbols = append(symbols, Symbol{Name: name, Detail: detail, Kind: SymbolImport,
				Span: p.span(start, node.End()), SelectionSpan: selection})
		case *ast.TypeSpec:
			if node.Name == nil || node.Type == nil {
				continue
			}
			s := p.named(SymbolType, node.Name, start, node.End(), "")
			switch t := node.Type.(type) {
			case *ast.StructType:
				s.Kind, s.Children = SymbolStruct, p.fields(t.Fields, false)
			case *ast.InterfaceType:
				s.Kind, s.Children = SymbolInterface, p.fields(t.Methods, true)
			default:
				s.Detail = p.snippet(node.Type)
			}
			symbols = append(symbols, s)
		case *ast.ValueSpec:
			kind, detail := SymbolVariable, ""
			if decl.Tok == token.CONST {
				kind = SymbolConstant
			}
			if node.Type != nil {
				detail = p.snippet(node.Type)
			}
			for _, name := range node.Names {
				symbols = append(symbols, p.named(kind, name, start, node.End(), detail))
			}
		}
	}
	if decl.Tok == token.IMPORT && decl.Lparen.IsValid() {
		end := decl.Lparen + 1
		if decl.Rparen.IsValid() {
			end = decl.Rparen + 1
		} else if len(decl.Specs) != 0 {
			end = decl.Specs[len(decl.Specs)-1].End()
		}
		return []Symbol{{Name: "import", Kind: SymbolImports, Span: p.span(decl.TokPos, end),
			SelectionSpan: p.span(decl.TokPos, decl.TokPos+6), Children: symbols}}
	}
	return symbols
}

func (p goProjection) fields(list *ast.FieldList, methods bool) []Symbol {
	if list == nil {
		return nil
	}
	var out []Symbol
	for _, field := range list.List {
		if field.Type == nil {
			continue
		}
		detail := p.snippet(field.Type)
		kind := SymbolField
		if _, ok := field.Type.(*ast.FuncType); ok && methods && len(field.Names) != 0 {
			kind = SymbolMethod
		}
		if len(field.Names) == 0 {
			if id := embeddedIdent(field.Type); id != nil {
				out = append(out, p.named(kind, id, field.Pos(), field.End(), detail))
			} else if detail != "" {
				out = append(out, Symbol{Name: detail, Kind: kind, Span: p.span(field.Pos(), field.End()),
					SelectionSpan: p.span(field.Type.Pos(), field.Type.End())})
			}
		}
		for _, name := range field.Names {
			out = append(out, p.named(kind, name, field.Pos(), field.End(), detail))
		}
	}
	return out
}

func embeddedIdent(expr ast.Expr) *ast.Ident {
	switch t := expr.(type) {
	case *ast.Ident:
		return t
	case *ast.SelectorExpr:
		return t.Sel
	case *ast.StarExpr:
		return embeddedIdent(t.X)
	case *ast.IndexExpr:
		return embeddedIdent(t.X)
	case *ast.IndexListExpr:
		return embeddedIdent(t.X)
	}
	return nil
}
