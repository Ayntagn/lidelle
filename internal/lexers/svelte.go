package lexers

import (
	"github.com/alecthomas/chroma/v2" // nolint
)

// Svelte lexer.
var Svelte = Register(chroma.DelegatingLexer(HTML, chroma.MustNewLexer(
	&chroma.Config{
		Name:      "Svelte",
		Aliases:   []string{"svelte"},
		Filenames: []string{"*.svelte"},
		MimeTypes: []string{"application/x-svelte"},
		DotAll:    true,
	},
	svelteRules,
)))

func svelteRules() chroma.Rules {
	return chroma.Rules{
		"root": {
			// Let HTML handle the comments, including comments containing script and style tags
			{Pattern: `<!--`, Type: chroma.Other, Mutator: chroma.Push("comment")},
			{Pattern:
			// Highlight script and style tags based on lang attribute
			// and allow attributes besides lang
			`(<\s*(?:script|style).*?lang\s*=\s*['"])` +
				`(.+?)(['"].*?>)` +
				`(.+?)` +
				`(<\s*/\s*(?:script|style)\s*>)`, Type: chroma.UsingByGroup(2, 4, chroma.Other, chroma.Other, chroma.Other, chroma.Other, chroma.Other), Mutator: nil,
			},
			{Pattern:
			// Make sure `{` is not inside script or style tags
			`(?<!<\s*(?:script|style)(?:(?!(?:script|style)\s*>).)*?)` +
				`{` +
				`(?!(?:(?!<\s*(?:script|style)).)*?(?:script|style)\s*>)`, Type: chroma.Punctuation, Mutator: chroma.Push("templates"),
			},
			// on:submit|preventDefault
			{Pattern: `(?<=\s+on:\w+(?:\|\w+)*)\|(?=\w+)`, Type: chroma.Operator, Mutator: nil},
			{Pattern: `.+?`, Type: chroma.Other, Mutator: nil},
		},
		"comment": {
			{Pattern: `-->`, Type: chroma.Other, Mutator: chroma.Pop(1)},
			{Pattern: `.+?`, Type: chroma.Other, Mutator: nil},
		},
		"templates": {
			{Pattern: `}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			// Let TypeScript handle strings and the curly braces inside them
			{Pattern: `(?<!(?<!\\)\\)(['"` + "`])" + `.*?(?<!(?<!\\)\\)\1`, Type: chroma.Using("TypeScript"), Mutator: nil},
			// If there is another opening curly brace push to templates again
			{Pattern: "{", Type: chroma.Punctuation, Mutator: chroma.Push("templates")},
			{Pattern: `@(debug|html)\b`, Type: chroma.Keyword, Mutator: nil},
			{Pattern: `(#await)(\s+)(\w+)(\s+)(then|catch)(\s+)(\w+)`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text, chroma.Using("TypeScript"), chroma.Text, chroma.
				Keyword, chroma.Text, chroma.Using("TypeScript"),
			), Mutator: nil,
			},
			{Pattern: `(#|/)(await|each|if|key)\b`, Type: chroma.Keyword, Mutator: nil},
			{Pattern: `(:else)(\s+)(if)?\b`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text, chroma.Keyword), Mutator: nil},
			{Pattern: `:(catch|then)\b`, Type: chroma.Keyword, Mutator: nil},
			{Pattern: `[^{}]+`, Type: chroma.Using("TypeScript"), Mutator: nil},
		},
	}
}
