package lexers

import (
	"github.com/alecthomas/chroma/v2" // nolint
)

// Genshi Text lexer.
var GenshiText = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:      "Genshi Text",
		Aliases:   []string{"genshitext"},
		Filenames: []string{},
		MimeTypes: []string{"application/x-genshi-text", "text/x-genshi"},
	},
	genshiTextRules,
))

func genshiTextRules() chroma.Rules {
	return chroma.Rules{
		"root": {
			{Pattern: `[^#$\s]+`, Type: chroma.Other, Mutator: nil},
			{Pattern: `^(\s*)(##.*)$`, Type: chroma.ByGroups(chroma.Text, chroma.Comment), Mutator: nil},
			{Pattern: `^(\s*)(#)`, Type: chroma.ByGroups(chroma.Text, chroma.CommentPreproc), Mutator: chroma.Push("directive")}, chroma.
				Include("variable"), {Pattern: `[#$\s]`, Type: chroma.Other, Mutator: nil},
		},
		"directive": {
			{Pattern: `\n`, Type: chroma.Text, Mutator: chroma.Pop(1)},
			{Pattern: `(?:def|for|if)\s+.*`, Type: chroma.Using("Python"), Mutator: chroma.Pop(1)},
			{Pattern: `(choose|when|with)([^\S\n]+)(.*)`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text, chroma.Using("Python")), Mutator: chroma.Pop(1)},
			{Pattern: `(choose|otherwise)\b`, Type: chroma.Keyword, Mutator: chroma.Pop(1)},
			{Pattern: `(end\w*)([^\S\n]*)(.*)`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text, chroma.Comment), Mutator: chroma.Pop(1)},
		},
		"variable": {
			{Pattern: `(?<!\$)(\$\{)(.+?)(\})`, Type: chroma.ByGroups(chroma.CommentPreproc, chroma.Using("Python"), chroma.CommentPreproc), Mutator: nil},
			{Pattern: `(?<!\$)(\$)([a-zA-Z_][\w.]*)`, Type: chroma.NameVariable, Mutator: nil},
		},
	}
}

// Html+Genshi lexer.
var GenshiHTMLTemplate = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:         "Genshi HTML",
		Aliases:      []string{"html+genshi", "html+kid"},
		Filenames:    []string{},
		MimeTypes:    []string{"text/html+genshi"},
		NotMultiline: true,
		DotAll:       true,
	},
	genshiMarkupRules,
))

// Genshi lexer.
var Genshi = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:         "Genshi",
		Aliases:      []string{"genshi", "kid", "xml+genshi", "xml+kid"},
		Filenames:    []string{"*.kid"},
		MimeTypes:    []string{"application/x-genshi", "application/x-kid"},
		NotMultiline: true,
		DotAll:       true,
	},
	genshiMarkupRules,
))

func genshiMarkupRules() chroma.Rules {
	return chroma.Rules{
		"root": {
			{Pattern: `[^<$]+`, Type: chroma.Other, Mutator: nil},
			{Pattern: `(<\?python)(.*?)(\?>)`, Type: chroma.ByGroups(chroma.CommentPreproc, chroma.Using("Python"), chroma.CommentPreproc), Mutator: nil},
			{Pattern: `<\s*(script|style)\s*.*?>.*?<\s*/\1\s*>`, Type: chroma.Other, Mutator: nil},
			{Pattern: `<\s*py:[a-zA-Z0-9]+`, Type: chroma.NameTag, Mutator: chroma.Push("pytag")},
			{Pattern: `<\s*[a-zA-Z0-9:.]+`, Type: chroma.NameTag, Mutator: chroma.Push("tag")}, chroma.
				Include("variable"), {Pattern: `[<$]`, Type: chroma.Other, Mutator: nil},
		},
		"pytag": {
			{Pattern: `\s+`, Type: chroma.Text, Mutator: nil},
			{Pattern: `[\w:-]+\s*=`, Type: chroma.NameAttribute, Mutator: chroma.Push("pyattr")},
			{Pattern: `/?\s*>`, Type: chroma.NameTag, Mutator: chroma.Pop(1)},
		},
		"pyattr": {
			{Pattern: `(")(.*?)(")`, Type: chroma.ByGroups(chroma.LiteralString, chroma.Using("Python"), chroma.LiteralString), Mutator: chroma.Pop(1)},
			{Pattern: `(')(.*?)(')`, Type: chroma.ByGroups(chroma.LiteralString, chroma.Using("Python"), chroma.LiteralString), Mutator: chroma.Pop(1)},
			{Pattern: `[^\s>]+`, Type: chroma.LiteralString, Mutator: chroma.Pop(1)},
		},
		"tag": {
			{Pattern: `\s+`, Type: chroma.Text, Mutator: nil},
			{Pattern: `py:[\w-]+\s*=`, Type: chroma.NameAttribute, Mutator: chroma.Push("pyattr")},
			{Pattern: `[\w:-]+\s*=`, Type: chroma.NameAttribute, Mutator: chroma.Push("attr")},
			{Pattern: `/?\s*>`, Type: chroma.NameTag, Mutator: chroma.Pop(1)},
		},
		"attr": {
			{Pattern: `"`, Type: chroma.LiteralString, Mutator: chroma.Push("attr-dstring")},
			{Pattern: `'`, Type: chroma.LiteralString, Mutator: chroma.Push("attr-sstring")},
			{Pattern: `[^\s>]*`, Type: chroma.LiteralString, Mutator: chroma.Pop(1)},
		},
		"attr-dstring": {
			{Pattern: `"`, Type: chroma.LiteralString, Mutator: chroma.Pop(1)}, chroma.
				Include("strings"), {Pattern: `'`, Type: chroma.LiteralString, Mutator: nil},
		},
		"attr-sstring": {
			{Pattern: `'`, Type: chroma.LiteralString, Mutator: chroma.Pop(1)}, chroma.
				Include("strings"), {Pattern: `'`, Type: chroma.LiteralString, Mutator: nil},
		},
		"strings": {
			{Pattern: `[^"'$]+`, Type: chroma.LiteralString, Mutator: nil}, chroma.
				Include("variable"),
		},
		"variable": {
			{Pattern: `(?<!\$)(\$\{)(.+?)(\})`, Type: chroma.ByGroups(chroma.CommentPreproc, chroma.Using("Python"), chroma.CommentPreproc), Mutator: nil},
			{Pattern: `(?<!\$)(\$)([a-zA-Z_][\w\.]*)`, Type: chroma.NameVariable, Mutator: nil},
		},
	}
}
