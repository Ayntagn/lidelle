package lexers

import (
	"github.com/alecthomas/chroma/v2" // nolint
)

// Markless lexer.
var Markless = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:      "Markless",
		Aliases:   []string{"mess"},
		Filenames: []string{"*.mess", "*.markless"},
		MimeTypes: []string{"text/x-markless"},
	},
	marklessRules,
))

func marklessRules() chroma.Rules {
	return chroma.Rules{
		"root": {chroma.
			Include("block"),
		},
		// Block directives
		"block": {chroma.
			Include("header"), chroma.
			Include("ordered-list"), chroma.
			Include("unordered-list"), chroma.
			Include("code-block"), chroma.
			Include("blockquote"), chroma.
			Include("blockquote-header"), chroma.
			Include("align"), chroma.
			Include("comment"), chroma.
			Include("instruction"), chroma.
			Include("embed"), chroma.
			Include("footnote"), chroma.
			Include("horizontal-rule"), chroma.
			Include("paragraph"),
		},
		"header": {
			{Pattern: `(# )(.*)$`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericHeading), Mutator: chroma.Push("inline")},
			{Pattern: `(##+)(.*)$`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericSubheading), Mutator: chroma.Push("inline")},
		},
		"ordered-list": {
			{Pattern: `([0-9]+\.)`, Type: chroma.Keyword, Mutator: nil},
		},
		"unordered-list": {
			{Pattern: `(- )`, Type: chroma.Keyword, Mutator: nil},
		},
		"code-block": {
			{Pattern: `(::+)( *)(\w*)([^\n]*)(\n)([\w\W]*?)(^\1$)`, Type: chroma.UsingByGroup(3, 6, chroma.Keyword, chroma.TextWhitespace, chroma.NameFunction, chroma.String, chroma.TextWhitespace, chroma.Text, chroma.Keyword), Mutator: nil},
		},
		"blockquote": {
			{Pattern: `(\| )(.*)$`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericInserted), Mutator: nil},
		},
		"blockquote-header": {
			{Pattern: `(~ )([^|\n]+)(\| )(.*?\n)`, Type: chroma.ByGroups(chroma.Keyword, chroma.NameEntity, chroma.Keyword, chroma.GenericInserted), Mutator: chroma.Push("inline-blockquote")},
			{Pattern: `(~ )(.*)$`, Type: chroma.ByGroups(chroma.Keyword, chroma.NameEntity), Mutator: nil},
		},
		"inline-blockquote": {
			{Pattern: `^(   +)(\| )(.*$)`, Type: chroma.ByGroups(chroma.TextWhitespace, chroma.Keyword, chroma.GenericInserted), Mutator: nil}, chroma.
				Default(chroma.Pop(1)),
		},
		"align": {
			{Pattern: `(\|\|)|(\|<)|(\|>)|(><)`, Type: chroma.Keyword, Mutator: nil},
		},
		"comment": {
			{Pattern: `(;[; ]).*?$`, Type: chroma.CommentSingle, Mutator: nil},
		},
		"instruction": {
			{Pattern: `(! )([^ ]+)(.+?)$`, Type: chroma.ByGroups(chroma.Keyword, chroma.NameFunction, chroma.NameVariable), Mutator: nil},
		},
		"embed": {
			{Pattern: `(\[ )([^ ]+)( )([^,\]\n]+)`, Type: chroma.ByGroups(chroma.Keyword, chroma.NameFunction, chroma.TextWhitespace, chroma.String), Mutator: chroma.Push("embed-options")},
		},
		"embed-options": {
			{Pattern: `\\.`, Type: chroma.Text, Mutator: nil},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: nil},
			{Pattern: `\]?$`, Type: chroma.Keyword, Mutator: chroma.Pop(1)},
			// Generic key or key/value pair
			{Pattern: `( *)([^, \]\n]+)([^,\]\n]+)?`, Type: chroma.ByGroups(chroma.TextWhitespace, chroma.NameFunction, chroma.String), Mutator: nil},
			{Pattern: `.`, Type: chroma.Text, Mutator: nil},
		},
		"footnote": {
			{Pattern: `(\[)([0-9]+)(\])`, Type: chroma.ByGroups(chroma.Keyword, chroma.NameVariable, chroma.Keyword), Mutator: chroma.Push("inline")},
		},
		"horizontal-rule": {
			{Pattern: `(==+)$`, Type: chroma.LiteralOther, Mutator: nil},
		},
		"paragraph": {
			{Pattern: ` *`, Type: chroma.TextWhitespace, Mutator: chroma.Push("inline")},
		},
		// Inline directives
		"inline": {chroma.
			Include("escapes"), chroma.
			Include("dashes"), chroma.
			Include("newline"), chroma.
			Include("italic"), chroma.
			Include("underline"), chroma.
			Include("bold"), chroma.
			Include("strikethrough"), chroma.
			Include("code"), chroma.
			Include("compound"), chroma.
			Include("footnote-reference"), chroma.
			Include("subtext"), chroma.
			Include("subtext"), chroma.
			Include("url"), {Pattern: `.`, Type: chroma.Text, Mutator: nil},
			{Pattern: `\n`, Type: chroma.TextWhitespace, Mutator: chroma.Pop(1)},
		},
		"escapes": {
			{Pattern: `\\.`, Type: chroma.Text, Mutator: nil},
		},
		"dashes": {
			{Pattern: `-{2,3}`, Type: chroma.TextPunctuation, Mutator: nil},
		},
		"newline": {
			{Pattern: `-/-`, Type: chroma.TextWhitespace, Mutator: nil},
		},
		"italic": {
			{Pattern: `(//)(.*?)(\1)`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericEmph, chroma.Keyword), Mutator: nil},
		},
		"underline": {
			{Pattern: `(__)(.*?)(\1)`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericUnderline, chroma.Keyword), Mutator: nil},
		},
		"bold": {
			{Pattern: `(\*\*)(.*?)(\1)`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericStrong, chroma.Keyword), Mutator: nil},
		},
		"strikethrough": {
			{Pattern: `(<-)(.*?)(->)`, Type: chroma.ByGroups(chroma.Keyword, chroma.GenericDeleted, chroma.Keyword), Mutator: nil},
		},
		"code": {
			{Pattern: "(``+)(.*?)(\\1)", Type: chroma.ByGroups(chroma.Keyword, chroma.LiteralStringBacktick, chroma.Keyword), Mutator: nil},
		},
		"compound": {
			{Pattern: `(''+)(.*?)(''\()`, Type: chroma.ByGroups(chroma.Keyword, chroma.UsingSelf("inline"), chroma.Keyword), Mutator: chroma.Push("compound-options")},
		},
		"compound-options": {
			{Pattern: `\\.`, Type: chroma.Text, Mutator: nil},
			{Pattern: `,`, Type: chroma.Punctuation, Mutator: nil},
			{Pattern: `\)`, Type: chroma.Keyword, Mutator: chroma.Pop(1)},
			// Hex Color
			{Pattern: ` *#[0-9A-Fa-f]{3,6} *`, Type: chroma.LiteralNumberHex, Mutator: nil},
			// Named Color
			{Pattern: ` *(indian-red|light-coral|salmon|dark-salmon|light-salmon|crimson|red|firebrick|dark-red|pink|light-pink|hot-pink|deep-pink|medium-violet-red|pale-violet-red|coral|tomato|orange-red|dark-orange|orange|gold|yellow|light-yellow|lemon-chiffon|light-goldenrod-yellow|papayawhip|moccasin|peachpuff|pale-goldenrod|khaki|dark-khaki|lavender|thistle|plum|violet|orchid|fuchsia|magenta|medium-orchid|medium-purple|rebecca-purple|blue-violet|dark-violet|dark-orchid|dark-magenta|purple|indigo|slate-blue|dark-slate-blue|medium-slate-blue|green-yellow|chartreuse|lawn-green|lime|lime-green|pale-green|light-green|medium-spring-green|spring-green|medium-sea-green|sea-green|forest-green|green|dark-green|yellow-green|olive-drab|olive|dark-olive-green|medium-aquamarine|dark-sea-green|light-sea-green|dark-cyan|teal|aqua|cyan|light-cyan|pale-turquoise|aquamarine|turquoise|medium-turquoise|dark-turquoise|cadet-blue|steel-blue|light-steel-blue|powder-blue|light-blue|sky-blue|light-sky-blue|deep-sky-blue|dodger-blue|cornflower-blue|royal-blue|blue|medium-blue|dark-blue|navy|midnight-blue|cornsilk|blanched-almond|bisque|navajo-white|wheat|burlywood|tan|rosy-brown|sandy-brown|goldenrod|dark-goldenrod|peru|chocolate|saddle-brown|sienna|brown|maroon|white|snow|honeydew|mintcream|azure|alice-blue|ghost-white|white-smoke|seashell|beige|oldlace|floral-white|ivory|antique-white|linen|lavenderblush|mistyrose|gainsboro|light-gray|silver|dark-gray|gray|dim-gray|light-slate-gray|slate-gray|dark-slate-gray) *`, Type: chroma.LiteralOther, Mutator: nil},
			// Named size
			{Pattern: ` *(microscopic|tiny|small|normal|big|large|huge|gigantic) *`, Type: chroma.NameTag, Mutator: nil},
			// Options
			{Pattern: ` *(bold|italic|underline|strikethrough|subtext|supertext|spoiler) *`, Type: chroma.NameBuiltin, Mutator: nil},
			// URL. Note the missing ) and , in the match.
			{Pattern: ` *\w[-\w+.]*://[\w$\-_.+!*'(&/:;=?@z%#\\]+ *`, Type: chroma.String, Mutator: nil},
			// Generic key or key/value pair
			{Pattern: `( *)([^, )]+)( [^,)]+)?`, Type: chroma.ByGroups(chroma.TextWhitespace, chroma.NameFunction, chroma.String), Mutator: nil},
			{Pattern: `.`, Type: chroma.Text, Mutator: nil},
		},
		"footnote-reference": {
			{Pattern: `(\[)([0-9]+)(\])`, Type: chroma.ByGroups(chroma.Keyword, chroma.NameVariable, chroma.Keyword), Mutator: nil},
		},
		"subtext": {
			{Pattern: `(v\()(.*?)(\))`, Type: chroma.ByGroups(chroma.Keyword, chroma.UsingSelf("inline"), chroma.Keyword), Mutator: nil},
		},
		"supertext": {
			{Pattern: `(\^\()(.*?)(\))`, Type: chroma.ByGroups(chroma.Keyword, chroma.UsingSelf("inline"), chroma.Keyword), Mutator: nil},
		},
		"url": {
			{Pattern: `\w[-\w+.]*://[\w\$\-_.+!*'()&,/:;=?@z%#\\]+`, Type: chroma.String, Mutator: nil},
		},
	}
}
