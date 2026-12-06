package lexers

import (
	"strings"

	"github.com/alecthomas/chroma/v2" // nolint
)

// phtml lexer is PHP in HTML.
var _ = Register(chroma.DelegatingLexer(HTML, chroma.MustNewLexer(
	&chroma.Config{
		Name:            "PHTML",
		Aliases:         []string{"phtml"},
		Filenames:       []string{"*.phtml", "*.php", "*.php[345]", "*.inc"},
		MimeTypes:       []string{"application/x-php", "application/x-httpd-php", "application/x-httpd-php3", "application/x-httpd-php4", "application/x-httpd-php5", "text/x-php"},
		DotAll:          true,
		CaseInsensitive: true,
		EnsureNL:        true,
		Priority:        2,
	},
	func() chroma.Rules {
		return Get("PHP").(*xmlLexer).load().MustRules().
			Rename("root", "php").
			Merge(chroma.Rules{
				"root": {
					{Pattern: `<\?(php)?`, Type: chroma.CommentPreproc, Mutator: chroma.Push("php")},
					{Pattern: `[^<]+`, Type: chroma.Other, Mutator: nil},
					{Pattern: `<`, Type: chroma.Other, Mutator: nil},
				},
			})
	},
).SetAnalyser(func(text string) float32 {
	if strings.Contains(text, "<?php") {
		return 0.5
	}
	return 0.0
})))
