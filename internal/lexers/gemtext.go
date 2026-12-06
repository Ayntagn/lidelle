package lexers

import (
	"github.com/alecthomas/chroma/v2" // nolint
)

// Gemtext lexer.
var Gemtext = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:      "Gemtext",
		Aliases:   []string{"gemtext", "gmi", "gmni", "gemini"},
		Filenames: []string{"*.gmi", "*.gmni", "*.gemini"},
		MimeTypes: []string{"text/gemini"},
	},
	gemtextRules,
))

func gemtextRules() chroma.Rules {
	return chroma.Rules{
		"root": {
			{Pattern: `^(#[^#].+\r?\n)`, Type: chroma.ByGroups(chroma.GenericHeading), Mutator: nil},
			{Pattern: `^(#{2,3}.+\r?\n)`, Type: chroma.ByGroups(chroma.GenericSubheading), Mutator: nil},
			{Pattern: `^(\* )(.+\r?\n)`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text), Mutator: nil},
			{Pattern: `^(>)(.+\r?\n)`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericEmph), Mutator: nil},
			{Pattern: "^(```\\r?\\n)([\\w\\W]*?)(^```)(.+\\r?\\n)?", Type: chroma.ByGroups(chroma.String, chroma.Text, chroma.String, chroma.Comment), Mutator: nil},
			{Pattern: "^(```)(\\w+)(\\r?\\n)([\\w\\W]*?)(^```)(.+\\r?\\n)?", Type: chroma.UsingByGroup(2, 4, chroma.String, chroma.String, chroma.String, chroma.Text, chroma.String, chroma.Comment), Mutator: nil},
			{Pattern: "^(```)(.+\\r?\\n)([\\w\\W]*?)(^```)(.+\\r?\\n)?", Type: chroma.ByGroups(chroma.String, chroma.String, chroma.Text, chroma.String, chroma.Comment), Mutator: nil},
			{Pattern: `^(=>)(\s*)([^\s]+)(\s*)$`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text, chroma.NameAttribute, chroma.Text), Mutator: nil},
			{Pattern: `^(=>)(\s*)([^\s]+)(\s+)(.+)$`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text, chroma.NameAttribute, chroma.Text, chroma.NameTag), Mutator: nil},
			{Pattern: `(.|(?:\r?\n))`, Type: chroma.ByGroups(chroma.Text), Mutator: nil},
		},
	}
}
