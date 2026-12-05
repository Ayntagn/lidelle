package syntax_test

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"

	"lidelle/internal/kernel/syntax"
	"lidelle/internal/kernel/text"
)

func analyze(t *testing.T, language text.LanguageID, source string) syntax.Analysis {
	t.Helper()
	s := text.NewSnapshot(text.Ref{Doc: "source", Revision: 7}, language, "test", source)
	a, err := syntax.Analyze(t.Context(), s)
	if err != nil {
		t.Fatal(err)
	}
	if a.Ref != s.Ref() || a.Language != language {
		t.Fatalf("analysis identity = %+v, %q", a.Ref, a.Language)
	}
	previousEnd := 0
	for _, token := range a.Tokens {
		if token.Span.Start < previousEnd || token.Span.End <= token.Span.Start || token.Span.End > len(source) {
			t.Fatalf("invalid token range %+v after %d", token, previousEnd)
		}
		previousEnd = token.Span.End
	}
	return a
}

func hasToken(a syntax.Analysis, source, word string, kind syntax.TokenKind) bool {
	return slices.ContainsFunc(a.Tokens, func(token syntax.Token) bool {
		return token.Kind == kind && source[token.Span.Start:token.Span.End] == word
	})
}

func TestGoAnalysisAndQueries(t *testing.T) {
	source := "package 示例\n\nimport (\n io \"io\"\n _ \"embed\"\n)\n\n" +
		"/* multi\ncomment */\n" +
		"type Box[T any] struct {\n Name string\n *io.SectionReader\n}\n\n" +
		"type Reader interface {\n Read([]byte) (int, error)\n}\n\n" +
		"const flag = true\nvar x, y int\n" +
		"func (r *Box[T]) Method() int {\n var local = `)]🙂`\n _ = '中'; return len(local) + 1\n}\n"
	a := analyze(t, text.Go, source)
	if len(a.Diagnostics) != 0 || a.GoAST == nil || a.GoAST.File == nil {
		t.Fatalf("valid Go diagnostics = %+v, AST = %v", a.Diagnostics, a.GoAST)
	}
	for word, kind := range map[string]syntax.TokenKind{
		"package": syntax.TokenKeyword, "示例": syntax.TokenIdentifier, "int": syntax.TokenBuiltinType,
		"`)]🙂`": syntax.TokenRawString, "'中'": syntax.TokenRune, "1": syntax.TokenNumber,
		"/* multi\ncomment */": syntax.TokenComment, "+": syntax.TokenOperator, ";": syntax.TokenPunctuation,
	} {
		if !hasToken(a, source, word, kind) {
			t.Errorf("missing %s %q", kind, word)
		}
	}
	gotSemicolons := 0
	for _, token := range a.Tokens {
		if source[token.Span.Start:token.Span.End] == ";" {
			gotSemicolons++
		}
	}
	if gotSemicolons != 1 || hasToken(a, source, "\n", syntax.TokenPunctuation) {
		t.Errorf("unexpected semicolon spans (%d explicit)", gotSemicolons)
	}
	for _, kind := range []syntax.FoldKind{syntax.FoldImports, syntax.FoldBlock, syntax.FoldComment} {
		if !slices.ContainsFunc(a.Folds, func(fold syntax.FoldRange) bool { return fold.Kind == kind }) {
			t.Errorf("missing %s fold", kind)
		}
	}
	local := strings.Index(source, "local")
	path := syntax.SymbolAt(a, local)
	if len(path) != 2 || path[0].Kind != syntax.SymbolMethod || path[0].Detail != "(r *Box[T])" ||
		path[1].Name != "local" || source[path[1].SelectionSpan.Start:path[1].SelectionSpan.End] != "local" {
		t.Errorf("method breadcrumb = %+v", path)
	}
	for name, kind := range map[string]syntax.SymbolKind{"Name": syntax.SymbolField, "Read(": syntax.SymbolMethod, "SectionReader": syntax.SymbolField} {
		path := syntax.SymbolAt(a, strings.Index(source, name))
		if len(path) != 2 || path[1].Kind != kind {
			t.Errorf("%s breadcrumb = %+v", name, path)
		}
	}
	open := strings.Index(source, "struct {") + len("struct ")
	pair, ok := syntax.FindMatchingBracket(a, open)
	if !ok || pair.Close.Start != strings.Index(source, "}\n\ntype") {
		t.Errorf("struct brace = %+v, %t", pair, ok)
	}
	expanded := syntax.EnclosingSpans(a, text.Span{Start: local, End: local + len("local")})
	if len(expanded) < 3 || expanded[len(expanded)-1] != path[0].Span {
		t.Errorf("selection expansion = %+v", expanded)
	}
}

func TestPartialGoPhysicalDiagnostics(t *testing.T) {
	source := "package p\n//line elsewhere.go:900\nfunc unfinished() {\n var 名 = \"broken\n"
	a := analyze(t, text.Go, source)
	if a.GoAST == nil || len(a.GoAST.File.Decls) == 0 || len(a.Symbols) < 2 || len(a.Tokens) == 0 {
		t.Fatalf("partial result discarded: %+v", a)
	}
	open := strings.IndexByte(source, '"')
	if !slices.ContainsFunc(a.Diagnostics, func(d syntax.Diagnostic) bool {
		return d.Span.Start == open && strings.Contains(d.Message, "string literal not terminated")
	}) {
		t.Errorf("missing physical diagnostic at %d: %+v", open, a.Diagnostics)
	}
}

func TestJSONOutlineAndRecovery(t *testing.T) {
	source := "{\n \"中文\": [{\"a\": true}, {\"b\": null}],\n \"n\": -3.2e+4,\n \"emoji\": \"🙂\"\n}"
	a := analyze(t, text.JSON, source)
	if len(a.Diagnostics) != 0 || len(a.Symbols) != 3 || a.Symbols[0].Name != "中文" || len(a.Symbols[0].Children) != 2 {
		t.Fatalf("JSON outline = %+v, diagnostics = %+v", a.Symbols, a.Diagnostics)
	}
	for word, kind := range map[string]syntax.TokenKind{
		"\"中文\"": syntax.TokenKey, "true": syntax.TokenBool, "null": syntax.TokenNull,
		"-3.2e+4": syntax.TokenNumber, "\"🙂\"": syntax.TokenString, "[": syntax.TokenPunctuation,
	} {
		if !hasToken(a, source, word, kind) {
			t.Errorf("missing %s %q", kind, word)
		}
	}
	if len(a.Brackets) != 4 || len(a.Folds) == 0 {
		t.Errorf("JSON structure = %+v, %+v", a.Brackets, a.Folds)
	}
	for _, tc := range []struct {
		src  string
		want int
	}{
		{`{"ok":true}xyz`, len(`{"ok":true}`)},
		{`{"ok":"\q"}`, strings.IndexByte(`{"ok":"\q"}`, 'q')},
		{`{"ok":"🙂`, len(`{"ok":"🙂`)},
		{`{"ok":[1`, len(`{"ok":[1`)},
		{"", 0},
	} {
		partial := analyze(t, text.JSON, tc.src)
		if len(partial.Diagnostics) != 1 || partial.Diagnostics[0].Span.Start != tc.want {
			t.Errorf("diagnostics for %q = %+v; want byte %d", tc.src, partial.Diagnostics, tc.want)
		}
		if tc.src != "" && len(partial.Symbols) != 1 {
			t.Errorf("partial outline for %q = %+v", tc.src, partial.Symbols)
		}
	}
}

func TestCodeLexerResumesBetweenLines(t *testing.T) {
	tokens, state := syntax.LexLine(text.Rust, `let val = r#"abc`, syntax.LineState{})
	if len(tokens) != 4 || tokens[3].Kind != syntax.TokenRawString {
		t.Fatalf("opening line tokens = %+v", tokens)
	}
	tokens, state = syntax.LexLine(text.Rust, `[hidden]"#; fn next() {}`, state)
	if len(tokens) < 3 || tokens[0].Kind != syntax.TokenRawString || tokens[0].Span.End != len(`[hidden]"#`) ||
		tokens[2].Kind != syntax.TokenKeyword || state != (syntax.LineState{}) {
		t.Errorf("resumed line tokens = %+v", tokens)
	}
	for _, tc := range []struct {
		lang text.LanguageID
		src  string
		word string
		kind syntax.TokenKind
	}{
		{text.Swift, "/* outer\n /* nested */\n */ let v = #\"{x}\"#", "/* outer\n /* nested */\n */", syntax.TokenComment},
		{text.Python, "def a():\n    value = r\"\"\"text\n[inside]\n\"\"\"\n    return value\n", "r\"\"\"text\n[inside]\n\"\"\"", syntax.TokenRawString},
		{text.JavaScript, "const x = `[line\n2]`; // ignore\n", "`[line\n2]`", syntax.TokenRawString},
		{text.TSX, "interface Thing { x: string }", "interface", syntax.TokenKeyword},
		{text.C, "char x = 'a';", "'a'", syntax.TokenRune},
		{text.CPP, "auto x = R\"test({\n})test\";", "R\"test({\n})test\"", syntax.TokenRawString},
		{text.Shell, "echo word#value # comment", "# comment", syntax.TokenComment},
		{text.YAML, "a: true # value", "true", syntax.TokenBool},
		{text.TOML, "a = '''raw\nvalue'''", "'''raw\nvalue'''", syntax.TokenRawString},
		{text.HTML, "<!-- [hidden] -->\n<div class=\"x\">", "div", syntax.TokenTag},
		{text.CSS, "/* start\nend */ .a { color: red; }", "/* start\nend */", syntax.TokenComment},
		{text.SQL, "SELECT $str$don't\nparse$str$;", "$str$don't\nparse$str$", syntax.TokenRawString},
	} {
		t.Run(string(tc.lang), func(t *testing.T) {
			a := analyze(t, tc.lang, tc.src)
			if !hasToken(a, tc.src, tc.word, tc.kind) {
				t.Errorf("missing %s token %q: %+v", tc.kind, tc.word, a.Tokens)
			}
			if tc.lang == text.Python && (len(a.Symbols) != 1 || a.Symbols[0].Name != "a" ||
				!slices.ContainsFunc(a.Folds, func(f syntax.FoldRange) bool { return f.Kind == syntax.FoldIndent })) {
				t.Errorf("missing Python outline or indentation fold: %+v", a)
			}
		})
	}
}

func TestTeXAndMarkdownDelegation(t *testing.T) {
	source := "\\section*[Short]{中文 {Title}}\n$ x + 2 $ % \\section{hidden}\n" +
		"\\subsection{Child}\n\\[\na^2\n\\]\n\\section{Next}\n"
	a := analyze(t, text.TeX, source)
	if len(a.Symbols) != 2 || a.Symbols[0].Name != "中文 {Title}" || len(a.Symbols[0].Children) != 1 ||
		a.Symbols[0].Children[0].Name != "Child" {
		t.Fatalf("TeX outline = %+v", a.Symbols)
	}
	if !hasToken(a, source, "% \\section{hidden}", syntax.TokenComment) ||
		!hasToken(a, source, "\\[", syntax.TokenMath) || !hasToken(a, source, "\\section", syntax.TokenCommand) {
		t.Errorf("TeX tokens = %+v", a.Tokens)
	}
	open := strings.Index(source, "\\[")
	if pair, ok := syntax.FindMatchingBracket(a, open); !ok || pair.Close.Start != strings.Index(source, "\\]") {
		t.Errorf("TeX display math delimiters = %+v, %t", pair, ok)
	}
	md := analyze(t, text.Markdown, "# Root\n\n## Child\ncontent")
	if len(md.Symbols) != 1 || len(md.Symbols[0].Children) != 1 || len(md.Folds) == 0 {
		t.Errorf("Markdown delegation = %+v", md)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := syntax.Analyze(ctx, text.Snapshot{}); !errors.Is(err, context.Canceled) {
		t.Errorf("canceled Analyze = %v", err)
	}
}

func FuzzPartialSyntax(f *testing.F) {
	f.Add("package p\nfunc f() {\nvar a = \"open")
	f.Add("type ( [ { ] } \x00\xff")
	f.Add(`{"a":[{"]":null},"\q`)
	f.Fuzz(func(t *testing.T, raw string) {
		source, _ := text.NormalizeLineEndings([]byte(raw))
		analyze(t, text.Go, source)
		analyze(t, text.JSON, source)
	})
}
