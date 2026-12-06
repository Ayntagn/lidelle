package lexers

import (
	"github.com/alecthomas/chroma/v2" // nolint
)

// Haxe lexer.
var Haxe = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:      "Haxe",
		Aliases:   []string{"hx", "haxe", "hxsl"},
		Filenames: []string{"*.hx", "*.hxsl"},
		MimeTypes: []string{"text/haxe", "text/x-haxe", "text/x-hx"},
		DotAll:    true,
	},
	haxeRules,
))

func haxeRules() chroma.Rules {
	return chroma.Rules{
		"root": {chroma.
			Include("spaces"), chroma.
			Include("meta"), {Pattern: `(?:package)\b`, Type: chroma.KeywordNamespace, Mutator: chroma.Push("semicolon", "package")},
			{Pattern: `(?:import)\b`, Type: chroma.KeywordNamespace, Mutator: chroma.Push("semicolon", "import")},
			{Pattern: `(?:using)\b`, Type: chroma.KeywordNamespace, Mutator: chroma.Push("semicolon", "using")},
			{Pattern: `(?:extern|private)\b`, Type: chroma.KeywordDeclaration, Mutator: nil},
			{Pattern: `(?:abstract)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("abstract")},
			{Pattern: `(?:class|interface)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("class")},
			{Pattern: `(?:enum)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("enum")},
			{Pattern: `(?:typedef)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("typedef")},
			{Pattern: `(?=.)`, Type: chroma.Text, Mutator: chroma.Push("expr-statement")},
		},
		"spaces": {
			{Pattern: `\s+`, Type: chroma.Text, Mutator: nil},
			{Pattern: `//[^\n\r]*`, Type: chroma.CommentSingle, Mutator: nil},
			{Pattern: `/\*.*?\*/`, Type: chroma.CommentMultiline, Mutator: nil},
			{Pattern: `(#)(if|elseif|else|end|error)\b`, Type: chroma.CommentPreproc, Mutator: chroma.MutatorFunc(haxePreProcMutator)},
		},
		"string-single-interpol": {
			{Pattern: `\$\{`, Type: chroma.LiteralStringInterpol, Mutator: chroma.Push("string-interpol-close", "expr")},
			{Pattern: `\$\$`, Type: chroma.LiteralStringEscape, Mutator: nil},
			{Pattern: `\$(?=(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+))`, Type: chroma.LiteralStringInterpol, Mutator: chroma.Push("ident")}, chroma.
				Include("string-single"),
		},
		"string-single": {
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Pop(1)},
			{Pattern: `\\.`, Type: chroma.LiteralStringEscape, Mutator: nil},
			{Pattern: `.`, Type: chroma.LiteralStringSingle, Mutator: nil},
		},
		"string-double": {
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Pop(1)},
			{Pattern: `\\.`, Type: chroma.LiteralStringEscape, Mutator: nil},
			{Pattern: `.`, Type: chroma.LiteralStringDouble, Mutator: nil},
		},
		"string-interpol-close": {
			{Pattern: `\$(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.LiteralStringInterpol, Mutator: nil},
			{Pattern: `\}`, Type: chroma.LiteralStringInterpol, Mutator: chroma.Pop(1)},
		},
		"package": {chroma.
			Include("spaces"), {Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.NameNamespace, Mutator: nil},
			{Pattern: `\.`, Type: chroma.Punctuation, Mutator: chroma.Push("import-ident")}, chroma.
				Default(chroma.Pop(1)),
		},
		"import": {chroma.
			Include("spaces"), {Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.NameNamespace, Mutator: nil},
			{Pattern: `\*`, Type: chroma.Keyword, Mutator: nil},
			{Pattern: `\.`, Type: chroma.Punctuation, Mutator: chroma.Push("import-ident")},
			{Pattern: `in`, Type: chroma.KeywordNamespace, Mutator: chroma.Push("ident")}, chroma.
				Default(chroma.Pop(1)),
		},
		"import-ident": {chroma.
			Include("spaces"), {Pattern: `\*`, Type: chroma.Keyword, Mutator: chroma.Pop(1)},
			{Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.NameNamespace, Mutator: chroma.Pop(1)},
		},
		"using": {chroma.
			Include("spaces"), {Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.NameNamespace, Mutator: nil},
			{Pattern: `\.`, Type: chroma.Punctuation, Mutator: chroma.Push("import-ident")}, chroma.
				Default(chroma.Pop(1)),
		},
		"preproc-error": {
			{Pattern: `\s+`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Push("#pop", "string-single")},
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Push("#pop", "string-double")}, chroma.
				Default(chroma.Pop(1)),
		},
		"preproc-expr": {
			{Pattern: `\s+`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `\!`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `\(`, Type: chroma.CommentPreproc, Mutator: chroma.Push("#pop", "preproc-parenthesis")},
			{Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.CommentPreproc, Mutator: chroma.Pop(1)},
			{Pattern: `\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: nil},
			{Pattern: `[0-9]+[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: nil},
			{Pattern: `[0-9]+\.[0-9]*[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: nil},
			{Pattern: `[0-9]+\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: nil},
			{Pattern: `[0-9]+\.(?!(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)|\.\.)`, Type: chroma.LiteralNumberFloat, Mutator: nil},
			{Pattern: `0x[0-9a-fA-F]+`, Type: chroma.LiteralNumberHex, Mutator: nil},
			{Pattern: `[0-9]+`, Type: chroma.LiteralNumberInteger, Mutator: nil},
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Push("#pop", "string-single")},
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Push("#pop", "string-double")},
		},
		"preproc-parenthesis": {
			{Pattern: `\s+`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `\)`, Type: chroma.CommentPreproc, Mutator: chroma.Pop(1)}, chroma.
				Default(chroma.Push("preproc-expr-in-parenthesis")),
		},
		"preproc-expr-chain": {
			{Pattern: `\s+`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `(?:%=|&=|\|=|\^=|\+=|\-=|\*=|/=|<<=|>\s*>\s*=|>\s*>\s*>\s*=|==|!=|<=|>\s*=|&&|\|\||<<|>>>|>\s*>|\.\.\.|<|>|%|&|\||\^|\+|\*|/|\-|=>|=)`, Type: chroma.CommentPreproc, Mutator: chroma.Push("#pop", "preproc-expr-in-parenthesis")}, chroma.
				Default(chroma.Pop(1)),
		},
		"preproc-expr-in-parenthesis": {
			{Pattern: `\s+`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `\!`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `\(`, Type: chroma.CommentPreproc, Mutator: chroma.Push("#pop", "preproc-expr-chain", "preproc-parenthesis")},
			{Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.CommentPreproc, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `[0-9]+[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `[0-9]+\.[0-9]*[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `[0-9]+\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `[0-9]+\.(?!(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)|\.\.)`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `0x[0-9a-fA-F]+`, Type: chroma.LiteralNumberHex, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `[0-9]+`, Type: chroma.LiteralNumberInteger, Mutator: chroma.Push("#pop", "preproc-expr-chain")},
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Push("#pop", "preproc-expr-chain", "string-single")},
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Push("#pop", "preproc-expr-chain", "string-double")},
		},
		"abstract": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("abstract-body"), chroma.Push("abstract-relation"), chroma.Push("abstract-opaque"), chroma.Push("type-param-constraint"), chroma.Push("type-name")),
		},
		"abstract-body": {chroma.
			Include("spaces"), {Pattern: `\{`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "class-body")},
		},
		"abstract-opaque": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "parenthesis-close", "type")}, chroma.
			Default(chroma.Pop(1)),
		},
		"abstract-relation": {chroma.
			Include("spaces"), {Pattern: `(?:to|from)`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("type")},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: nil}, chroma.
				Default(chroma.Pop(1)),
		},
		"meta": {chroma.
			Include("spaces"), {Pattern: `@`, Type: chroma.NameDecorator, Mutator: chroma.Push("meta-body", "meta-ident", "meta-colon")},
		},
		"meta-colon": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.NameDecorator, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Pop(1)),
		},
		"meta-ident": {chroma.
			Include("spaces"), {Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.NameDecorator, Mutator: chroma.Pop(1)},
		},
		"meta-body": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.NameDecorator, Mutator: chroma.Push("#pop", "meta-call")}, chroma.
			Default(chroma.Pop(1)),
		},
		"meta-call": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.NameDecorator, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Pop(1), chroma.Push("meta-call-sep"), chroma.Push("expr")),
		},
		"meta-call-sep": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.NameDecorator, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "meta-call")},
		},
		"typedef": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("typedef-body"), chroma.Push("type-param-constraint"), chroma.Push("type-name")),
		},
		"typedef-body": {chroma.
			Include("spaces"), {Pattern: `=`, Type: chroma.Operator, Mutator: chroma.Push("#pop", "optional-semicolon", "type")},
		},
		"enum": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("enum-body"), chroma.Push("bracket-open"), chroma.Push("type-param-constraint"), chroma.Push("type-name")),
		},
		"enum-body": {chroma.
			Include("spaces"), chroma.
			Include("meta"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Push("enum-member", "type-param-constraint")},
		},
		"enum-member": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "semicolon", "flag", "function-param")}, chroma.
			Default(chroma.Pop(1), chroma.Push("semicolon"), chroma.Push("flag")),
		},
		"class": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("class-body"), chroma.Push("bracket-open"), chroma.Push("extends"), chroma.Push("type-param-constraint"), chroma.Push("type-name")),
		},
		"extends": {chroma.
			Include("spaces"), {Pattern: `(?:extends|implements)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("type")},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: nil}, chroma.
				Default(chroma.Pop(1)),
		},
		"bracket-open": {chroma.
			Include("spaces"), {Pattern: `\{`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"bracket-close": {chroma.
			Include("spaces"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"class-body": {chroma.
			Include("spaces"), chroma.
			Include("meta"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `(?:static|public|private|override|dynamic|inline|macro)\b`, Type: chroma.KeywordDeclaration, Mutator: nil}, chroma.
				Default(chroma.Push("class-member")),
		},
		"class-member": {chroma.
			Include("spaces"), {Pattern: `(var)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "optional-semicolon", "var")},
			{Pattern: `(function)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "optional-semicolon", "class-method")},
		},
		"function-local": {chroma.
			Include("spaces"), {Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.NameFunction, Mutator: chroma.Push("#pop", "optional-expr", "flag", "function-param", "parenthesis-open", "type-param-constraint")}, chroma.
			Default(chroma.Pop(1), chroma.Push("optional-expr"), chroma.Push("flag"), chroma.Push("function-param"), chroma.Push("parenthesis-open"), chroma.Push("type-param-constraint")),
		},
		"optional-expr": {chroma.
			Include("spaces"), chroma.
			Include("expr"), chroma.
			Default(chroma.Pop(1)),
		},
		"class-method": {chroma.
			Include("spaces"), {Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.NameFunction, Mutator: chroma.Push("#pop", "optional-expr", "flag", "function-param", "parenthesis-open", "type-param-constraint")},
		},
		"function-param": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `\?`, Type: chroma.Punctuation, Mutator: nil},
			{Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Push("#pop", "function-param-sep", "assign", "flag")},
		},
		"function-param-sep": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "function-param")},
		},
		"prop-get-set": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "parenthesis-close", "prop-get-set-opt", "comma", "prop-get-set-opt")}, chroma.
			Default(chroma.Pop(1)),
		},
		"prop-get-set-opt": {chroma.
			Include("spaces"), {Pattern: `(?:default|null|never|dynamic|get|set)\b`, Type: chroma.Keyword, Mutator: chroma.Pop(1)},
			{Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Text, Mutator: chroma.Pop(1)},
		},
		"expr-statement": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("optional-semicolon"), chroma.Push("expr")),
		},
		"expr": {chroma.
			Include("spaces"), {Pattern: `@`, Type: chroma.NameDecorator, Mutator: chroma.Push("#pop", "optional-expr", "meta-body", "meta-ident", "meta-colon")},
			{Pattern: `(?:\+\+|\-\-|~(?!/)|!|\-)`, Type: chroma.Operator, Mutator: nil},
			{Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "expr-chain", "parenthesis")},
			{Pattern: `(?:static|public|private|override|dynamic|inline)\b`, Type: chroma.KeywordDeclaration, Mutator: nil},
			{Pattern: `(?:function)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "expr-chain", "function-local")},
			{Pattern: `\{`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "expr-chain", "bracket")},
			{Pattern: `(?:true|false|null)\b`, Type: chroma.KeywordConstant, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `(?:this)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `(?:cast)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "expr-chain", "cast")},
			{Pattern: `(?:try)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "catch", "expr")},
			{Pattern: `(?:var)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "var")},
			{Pattern: `(?:new)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "expr-chain", "new")},
			{Pattern: `(?:switch)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "switch")},
			{Pattern: `(?:if)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "if")},
			{Pattern: `(?:do)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "do")},
			{Pattern: `(?:while)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "while")},
			{Pattern: `(?:for)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "for")},
			{Pattern: `(?:untyped|throw)\b`, Type: chroma.Keyword, Mutator: nil},
			{Pattern: `(?:return)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "optional-expr")},
			{Pattern: `(?:macro)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "macro")},
			{Pattern: `(?:continue|break)\b`, Type: chroma.Keyword, Mutator: chroma.Pop(1)},
			{Pattern: `(?:\$\s*[a-z]\b|\$(?!(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)))`, Type: chroma.Name, Mutator: chroma.Push("#pop", "dollar")},
			{Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `[0-9]+[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `[0-9]+\.[0-9]*[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `[0-9]+\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `[0-9]+\.(?!(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)|\.\.)`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `0x[0-9a-fA-F]+`, Type: chroma.LiteralNumberHex, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `[0-9]+`, Type: chroma.LiteralNumberInteger, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Push("#pop", "expr-chain", "string-single-interpol")},
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Push("#pop", "expr-chain", "string-double")},
			{Pattern: `~/(\\\\|\\/|[^/\n])*/[gimsu]*`, Type: chroma.LiteralStringRegex, Mutator: chroma.Push("#pop", "expr-chain")},
			{Pattern: `\[`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "expr-chain", "array-decl")},
		},
		"expr-chain": {chroma.
			Include("spaces"), {Pattern: `(?:\+\+|\-\-)`, Type: chroma.Operator, Mutator: nil},
			{Pattern: `(?:%=|&=|\|=|\^=|\+=|\-=|\*=|/=|<<=|>\s*>\s*=|>\s*>\s*>\s*=|==|!=|<=|>\s*=|&&|\|\||<<|>>>|>\s*>|\.\.\.|<|>|%|&|\||\^|\+|\*|/|\-|=>|=)`, Type: chroma.Operator, Mutator: chroma.Push("#pop", "expr")},
			{Pattern: `(?:in)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "expr")},
			{Pattern: `\?`, Type: chroma.Operator, Mutator: chroma.Push("#pop", "expr", "ternary", "expr")},
			{Pattern: `(\.)((?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+))`, Type: chroma.ByGroups(chroma.Punctuation, chroma.Name), Mutator: nil},
			{Pattern: `\[`, Type: chroma.Punctuation, Mutator: chroma.Push("array-access")},
			{Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("call")}, chroma.
				Default(chroma.Pop(1)),
		},
		"macro": {chroma.
			Include("spaces"), chroma.
			Include("meta"), {Pattern: `:`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type")},
			{Pattern: `(?:extern|private)\b`, Type: chroma.KeywordDeclaration, Mutator: nil},
			{Pattern: `(?:abstract)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "optional-semicolon", "abstract")},
			{Pattern: `(?:class|interface)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "optional-semicolon", "macro-class")},
			{Pattern: `(?:enum)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "optional-semicolon", "enum")},
			{Pattern: `(?:typedef)\b`, Type: chroma.KeywordDeclaration, Mutator: chroma.Push("#pop", "optional-semicolon", "typedef")}, chroma.
				Default(chroma.Pop(1), chroma.Push("expr")),
		},
		"macro-class": {
			{Pattern: `\{`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "class-body")}, chroma.
				Include("class"),
		},
		"cast": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "parenthesis-close", "cast-type", "expr")}, chroma.
			Default(chroma.Pop(1), chroma.Push("expr")),
		},
		"cast-type": {chroma.
			Include("spaces"), {Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type")}, chroma.
			Default(chroma.Pop(1)),
		},
		"catch": {chroma.
			Include("spaces"), {Pattern: `(?:catch)\b`, Type: chroma.Keyword, Mutator: chroma.Push("expr", "function-param", "parenthesis-open")}, chroma.
			Default(chroma.Pop(1)),
		},
		"do": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("do-while"), chroma.Push("expr")),
		},
		"do-while": {chroma.
			Include("spaces"), {Pattern: `(?:while)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "parenthesis", "parenthesis-open")},
		},
		"while": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "expr", "parenthesis")},
		},
		"for": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "expr", "parenthesis")},
		},
		"if": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "else", "optional-semicolon", "expr", "parenthesis")},
		},
		"else": {chroma.
			Include("spaces"), {Pattern: `(?:else)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "expr")}, chroma.
			Default(chroma.Pop(1)),
		},
		"switch": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("switch-body"), chroma.Push("bracket-open"), chroma.Push("expr")),
		},
		"switch-body": {chroma.
			Include("spaces"), {Pattern: `(?:case|default)\b`, Type: chroma.Keyword, Mutator: chroma.Push("case-block", "case")},
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"case": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Pop(1), chroma.Push("case-sep"), chroma.Push("case-guard"), chroma.Push("expr")),
		},
		"case-sep": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "case")},
		},
		"case-guard": {chroma.
			Include("spaces"), {Pattern: `(?:if)\b`, Type: chroma.Keyword, Mutator: chroma.Push("#pop", "parenthesis", "parenthesis-open")}, chroma.
			Default(chroma.Pop(1)),
		},
		"case-block": {chroma.
			Include("spaces"), {Pattern: `(?!(?:case|default)\b|\})`, Type: chroma.Keyword, Mutator: chroma.Push("expr-statement")}, chroma.
			Default(chroma.Pop(1)),
		},
		"new": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("call"), chroma.Push("parenthesis-open"), chroma.Push("type")),
		},
		"array-decl": {chroma.
			Include("spaces"), {Pattern: `\]`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Pop(1), chroma.Push("array-decl-sep"), chroma.Push("expr")),
		},
		"array-decl-sep": {chroma.
			Include("spaces"), {Pattern: `\]`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "array-decl")},
		},
		"array-access": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("array-access-close"), chroma.Push("expr")),
		},
		"array-access-close": {chroma.
			Include("spaces"), {Pattern: `\]`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"comma": {chroma.
			Include("spaces"), {Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"colon": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"semicolon": {chroma.
			Include("spaces"), {Pattern: `;`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"optional-semicolon": {chroma.
			Include("spaces"), {Pattern: `;`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Pop(1)),
		},
		"ident": {chroma.
			Include("spaces"), {Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Pop(1)},
		},
		"dollar": {chroma.
			Include("spaces"), {Pattern: `\{`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "expr-chain", "bracket-close", "expr")}, chroma.
			Default(chroma.Pop(1), chroma.Push("expr-chain")),
		},
		"type-name": {chroma.
			Include("spaces"), {Pattern: `_*[A-Z]\w*`, Type: chroma.Name, Mutator: chroma.Pop(1)},
		},
		"type-full-name": {chroma.
			Include("spaces"), {Pattern: `\.`, Type: chroma.Punctuation, Mutator: chroma.Push("ident")}, chroma.
			Default(chroma.Pop(1)),
		},
		"type": {chroma.
			Include("spaces"), {Pattern: `\?`, Type: chroma.Punctuation, Mutator: nil},
			{Pattern: `(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Push("#pop", "type-check", "type-full-name")},
			{Pattern: `\{`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-check", "type-struct")},
			{Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-check", "type-parenthesis")},
		},
		"type-parenthesis": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("parenthesis-close"), chroma.Push("type")),
		},
		"type-check": {chroma.
			Include("spaces"), {Pattern: `->`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type")},
			{Pattern: `<(?!=)`, Type: chroma.Punctuation, Mutator: chroma.Push("type-param")}, chroma.
				Default(chroma.Pop(1)),
		},
		"type-struct": {chroma.
			Include("spaces"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `\?`, Type: chroma.Punctuation, Mutator: nil},
			{Pattern: `>`, Type: chroma.Punctuation, Mutator: chroma.Push("comma", "type")},
			{Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Push("#pop", "type-struct-sep", "type", "colon")}, chroma.
				Include("class-body"),
		},
		"type-struct-sep": {chroma.
			Include("spaces"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-struct")},
		},
		"type-param-type": {
			{Pattern: `\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Pop(1)},
			{Pattern: `[0-9]+[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Pop(1)},
			{Pattern: `[0-9]+\.[0-9]*[eE][+\-]?[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Pop(1)},
			{Pattern: `[0-9]+\.[0-9]+`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Pop(1)},
			{Pattern: `[0-9]+\.(?!(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)|\.\.)`, Type: chroma.LiteralNumberFloat, Mutator: chroma.Pop(1)},
			{Pattern: `0x[0-9a-fA-F]+`, Type: chroma.LiteralNumberHex, Mutator: chroma.Pop(1)},
			{Pattern: `[0-9]+`, Type: chroma.LiteralNumberInteger, Mutator: chroma.Pop(1)},
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Push("#pop", "string-single")},
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Push("#pop", "string-double")},
			{Pattern: `~/(\\\\|\\/|[^/\n])*/[gim]*`, Type: chroma.LiteralStringRegex, Mutator: chroma.Pop(1)},
			{Pattern: `\[`, Type: chroma.Operator, Mutator: chroma.Push("#pop", "array-decl")}, chroma.
				Include("type"),
		},
		"type-param": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("type-param-sep"), chroma.Push("type-param-type")),
		},
		"type-param-sep": {chroma.
			Include("spaces"), {Pattern: `>`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-param")},
		},
		"type-param-constraint": {chroma.
			Include("spaces"), {Pattern: `<(?!=)`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-param-constraint-sep", "type-param-constraint-flag", "type-name")}, chroma.
			Default(chroma.Pop(1)),
		},
		"type-param-constraint-sep": {chroma.
			Include("spaces"), {Pattern: `>`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-param-constraint-sep", "type-param-constraint-flag", "type-name")},
		},
		"type-param-constraint-flag": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-param-constraint-flag-type")}, chroma.
			Default(chroma.Pop(1)),
		},
		"type-param-constraint-flag-type": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type-param-constraint-flag-type-sep", "type")}, chroma.
			Default(chroma.Pop(1), chroma.Push("type")),
		},
		"type-param-constraint-flag-type-sep": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("type")},
		},
		"parenthesis": {chroma.
			Include("spaces"), chroma.
			Default(chroma.Pop(1), chroma.Push("parenthesis-close"), chroma.Push("flag"), chroma.Push("expr")),
		},
		"parenthesis-open": {chroma.
			Include("spaces"), {Pattern: `\(`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"parenthesis-close": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"var": {chroma.
			Include("spaces"), {Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Text, Mutator: chroma.Push("#pop", "var-sep", "assign", "flag", "prop-get-set")},
		},
		"var-sep": {chroma.
			Include("spaces"), {Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "var")}, chroma.
			Default(chroma.Pop(1)),
		},
		"assign": {chroma.
			Include("spaces"), {Pattern: `=`, Type: chroma.Operator, Mutator: chroma.Push("#pop", "expr")}, chroma.
			Default(chroma.Pop(1)),
		},
		"flag": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "type")}, chroma.
			Default(chroma.Pop(1)),
		},
		"ternary": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.Operator, Mutator: chroma.Pop(1)},
		},
		"call": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Pop(1), chroma.Push("call-sep"), chroma.Push("expr")),
		},
		"call-sep": {chroma.
			Include("spaces"), {Pattern: `\)`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "call")},
		},
		"bracket": {chroma.
			Include("spaces"), {Pattern: `(?!(?:\$\s*[a-z]\b|\$(?!(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+))))(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Push("#pop", "bracket-check")},
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Push("#pop", "bracket-check", "string-single")},
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Push("#pop", "bracket-check", "string-double")}, chroma.
				Default(chroma.Pop(1), chroma.Push("block")),
		},
		"bracket-check": {chroma.
			Include("spaces"), {Pattern: `:`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "object-sep", "expr")}, chroma.
			Default(chroma.Pop(1), chroma.Push("block"), chroma.Push("optional-semicolon"), chroma.Push("expr-chain")),
		},
		"block": {chroma.
			Include("spaces"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Push("expr-statement")),
		},
		"object": {chroma.
			Include("spaces"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
			Default(chroma.Pop(1), chroma.Push("object-sep"), chroma.Push("expr"), chroma.Push("colon"), chroma.Push("ident-or-string")),
		},
		"ident-or-string": {chroma.
			Include("spaces"), {Pattern: `(?!(?:function|class|static|var|if|else|while|do|for|break|return|continue|extends|implements|import|switch|case|default|public|private|try|untyped|catch|new|this|throw|extern|enum|in|interface|cast|override|dynamic|typedef|package|inline|using|null|true|false|abstract)\b)(?:_*[a-z]\w*|_+[0-9]\w*|_*[A-Z]\w*|_+|\$\w+)`, Type: chroma.Name, Mutator: chroma.Pop(1)},
			{Pattern: `'`, Type: chroma.LiteralStringSingle, Mutator: chroma.Push("#pop", "string-single")},
			{Pattern: `"`, Type: chroma.LiteralStringDouble, Mutator: chroma.Push("#pop", "string-double")},
		},
		"object-sep": {chroma.
			Include("spaces"), {Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: chroma.Push("#pop", "object")},
		},
	}
}

func haxePreProcMutator(state *chroma.LexerState) error {
	stack, ok := state.Get("haxe-pre-proc").([][]string)
	if !ok {
		stack = [][]string{}
	}

	proc := state.Groups[2]
	switch proc {
	case "if":
		stack = append(stack, state.Stack)
	case "else", "elseif":
		if len(stack) > 0 {
			state.Stack = stack[len(stack)-1]
		}
	case "end":
		if len(stack) > 0 {
			stack = stack[:len(stack)-1]
		}
	}

	if proc == "if" || proc == "elseif" {
		state.Stack = append(state.Stack, "preproc-expr")
	}

	if proc == "error" {
		state.Stack = append(state.Stack, "preproc-error")
	}
	state.Set("haxe-pre-proc", stack)
	return nil
}
