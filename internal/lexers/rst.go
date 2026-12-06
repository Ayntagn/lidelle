package lexers

import (
	"strings"

	"github.com/alecthomas/chroma/v2" // nolint
)

// Restructuredtext lexer.
var Restructuredtext = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:      "reStructuredText",
		Aliases:   []string{"rst", "rest", "restructuredtext"},
		Filenames: []string{"*.rst", "*.rest"},
		MimeTypes: []string{"text/x-rst", "text/prs.fallenstein.rst"},
	},
	restructuredtextRules,
))

func restructuredtextRules() chroma.Rules {
	return chroma.Rules{
		"root": {
			{Pattern: "^(=+|-+|`+|:+|\\.+|\\'+|\"+|~+|\\^+|_+|\\*+|\\++|#+)([ \\t]*\\n)(.+)(\\n)(\\1)(\\n)", Type: chroma.ByGroups(chroma.GenericHeading, chroma.Text, chroma.GenericHeading, chroma.Text, chroma.GenericHeading, chroma.Text), Mutator: nil},
			{Pattern: "^(\\S.*)(\\n)(={3,}|-{3,}|`{3,}|:{3,}|\\.{3,}|\\'{3,}|\"{3,}|~{3,}|\\^{3,}|_{3,}|\\*{3,}|\\+{3,}|#{3,})(\\n)", Type: chroma.ByGroups(chroma.GenericHeading, chroma.Text, chroma.GenericHeading, chroma.Text), Mutator: nil},
			{Pattern: `^(\s*)([-*+])( .+\n(?:\1  .+\n)*)`, Type: chroma.ByGroups(chroma.Text, chroma.LiteralNumber, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^(\s*)([0-9#ivxlcmIVXLCM]+\.)( .+\n(?:\1  .+\n)*)`, Type: chroma.ByGroups(chroma.Text, chroma.LiteralNumber, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^(\s*)(\(?[0-9#ivxlcmIVXLCM]+\))( .+\n(?:\1  .+\n)*)`, Type: chroma.ByGroups(chroma.Text, chroma.LiteralNumber, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^(\s*)([A-Z]+\.)( .+\n(?:\1  .+\n)+)`, Type: chroma.ByGroups(chroma.Text, chroma.LiteralNumber, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^(\s*)(\(?[A-Za-z]+\))( .+\n(?:\1  .+\n)+)`, Type: chroma.ByGroups(chroma.Text, chroma.LiteralNumber, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^(\s*)(\|)( .+\n(?:\|  .+\n)*)`, Type: chroma.ByGroups(chroma.Text, chroma.Operator, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^( *\.\.)(\s*)((?:source)?code(?:-block)?)(::)([ \t]*)([^\n]+)(\n[ \t]*\n)([ \t]+)(.*)(\n)((?:(?:\8.*|)\n)+)`, Type: chroma.EmitterFunc(rstCodeBlock), Mutator: nil},
			{Pattern: `^( *\.\.)(\s*)([\w:-]+?)(::)(?:([ \t]*)(.*))`, Type: chroma.ByGroups(chroma.Punctuation, chroma.Text, chroma.OperatorWord, chroma.Punctuation, chroma.Text, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^( *\.\.)(\s*)(_(?:[^:\\]|\\.)+:)(.*?)$`, Type: chroma.ByGroups(chroma.Punctuation, chroma.Text, chroma.NameTag, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^( *\.\.)(\s*)(\[.+\])(.*?)$`, Type: chroma.ByGroups(chroma.Punctuation, chroma.Text, chroma.NameTag, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^( *\.\.)(\s*)(\|.+\|)(\s*)([\w:-]+?)(::)(?:([ \t]*)(.*))`, Type: chroma.ByGroups(chroma.Punctuation, chroma.Text, chroma.NameTag, chroma.Text, chroma.OperatorWord, chroma.Punctuation, chroma.Text, chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `^ *\.\..*(\n( +.*\n|\n)+)?`, Type: chroma.CommentPreproc, Mutator: nil},
			{Pattern: `^( *)(:[a-zA-Z-]+:)(\s*)$`, Type: chroma.ByGroups(chroma.Text, chroma.NameClass, chroma.Text), Mutator: nil},
			{Pattern: `^( *)(:.*?:)([ \t]+)(.*?)$`, Type: chroma.ByGroups(chroma.Text, chroma.NameClass, chroma.Text, chroma.NameFunction), Mutator: nil},
			{Pattern: `^(\S.*(?<!::)\n)((?:(?: +.*)\n)+)`, Type: chroma.ByGroups(chroma.UsingSelf("inline"), chroma.UsingSelf("inline")), Mutator: nil},
			{Pattern: `(::)(\n[ \t]*\n)([ \t]+)(.*)(\n)((?:(?:\3.*|)\n)+)`, Type: chroma.ByGroups(chroma.LiteralStringEscape, chroma.Text, chroma.LiteralString, chroma.LiteralString, chroma.Text, chroma.LiteralString), Mutator: nil}, chroma.
				Include("inline"),
		},
		"inline": {
			{Pattern: `\\.`, Type: chroma.Text, Mutator: nil},
			{Pattern: "``", Type: chroma.LiteralString, Mutator: chroma.Push("literal")},
			{Pattern: "(`.+?)(<.+?>)(`__?)", Type: chroma.ByGroups(chroma.LiteralString, chroma.LiteralStringInterpol, chroma.LiteralString), Mutator: nil},
			{Pattern: "`.+?`__?", Type: chroma.LiteralString, Mutator: nil},
			{Pattern: "(`.+?`)(:[a-zA-Z0-9:-]+?:)?", Type: chroma.ByGroups(chroma.NameVariable, chroma.NameAttribute), Mutator: nil},
			{Pattern: "(:[a-zA-Z0-9:-]+?:)(`.+?`)", Type: chroma.ByGroups(chroma.NameAttribute, chroma.NameVariable), Mutator: nil},
			{Pattern: `\*\*.+?\*\*`, Type: chroma.GenericStrong, Mutator: nil},
			{Pattern: `\*.+?\*`, Type: chroma.GenericEmph, Mutator: nil},
			{Pattern: `\[.*?\]_`, Type: chroma.LiteralString, Mutator: nil},
			{Pattern: `<.+?>`, Type: chroma.NameTag, Mutator: nil},
			{Pattern: "[^\\\\\\n\\[*`:]+", Type: chroma.Text, Mutator: nil},
			{Pattern: `.`, Type: chroma.Text, Mutator: nil},
		},
		"literal": {
			{Pattern: "[^`]+", Type: chroma.LiteralString, Mutator: nil},
			{Pattern: "``((?=$)|(?=[-/:.,; \\n\\x00\\\u2010\\\u2011\\\u2012\\\u2013\\\u2014\\\u00a0\\'\\\"\\)\\]\\}\\>\\\u2019\\\u201d\\\u00bb\\!\\?]))", Type: chroma.LiteralString, Mutator: chroma.Pop(1)},
			{Pattern: "`", Type: chroma.LiteralString, Mutator: nil},
		},
	}
}

func rstCodeBlock(groups []string, state *chroma.LexerState) chroma.Iterator {
	iterators := []chroma.Iterator{}
	tokens := []chroma.Token{
		{Type: chroma.Punctuation, Value: groups[1]},
		{Type: chroma.Text, Value: groups[2]},
		{Type: chroma.OperatorWord, Value: groups[3]},
		{Type: chroma.Punctuation, Value: groups[4]},
		{Type: chroma.Text, Value: groups[5]},
		{Type: chroma.Keyword, Value: groups[6]},
		{Type: chroma.Text, Value: groups[7]},
	}
	code := strings.Join(groups[8:], "")
	lexer := Get(groups[6])
	if lexer == nil {
		tokens = append(tokens, chroma.Token{Type: chroma.String, Value: code})
		iterators = append(iterators, chroma.Literator(tokens...))
	} else {
		sub, err := lexer.Tokenise(nil, code)
		if err != nil {
			panic(err)
		}
		iterators = append(iterators, chroma.Literator(tokens...), sub)
	}
	return chroma.Concaterator(iterators...)
}
