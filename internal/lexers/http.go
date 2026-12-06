package lexers

import (
	"strings"

	"github.com/alecthomas/chroma/v2" // nolint
)

// HTTP lexer.
var HTTP = Register(httpBodyContentTypeLexer(chroma.MustNewLexer(
	&chroma.Config{
		Name:         "HTTP",
		Aliases:      []string{"http"},
		Filenames:    []string{},
		MimeTypes:    []string{},
		NotMultiline: true,
		DotAll:       true,
	},
	httpRules,
)))

func httpRules() chroma.Rules {
	return chroma.Rules{
		"root": {
			{Pattern: `(GET|POST|PUT|DELETE|HEAD|OPTIONS|TRACE|PATCH|CONNECT)( +)([^ ]+)( +)(HTTP)(/)([123](?:\.[01])?)(\r?\n|\Z)`, Type: chroma.ByGroups(chroma.NameFunction, chroma.Text, chroma.NameNamespace, chroma.Text, chroma.KeywordReserved, chroma.Operator, chroma.LiteralNumber, chroma.Text), Mutator: chroma.Push("headers")},
			{Pattern: `(HTTP)(/)([123](?:\.[01])?)( +)(\d{3})( *)([^\r\n]*)(\r?\n|\Z)`, Type: chroma.ByGroups(chroma.KeywordReserved, chroma.Operator, chroma.LiteralNumber, chroma.Text, chroma.LiteralNumber, chroma.Text, chroma.NameException, chroma.Text), Mutator: chroma.Push("headers")},
		},
		"headers": {
			{Pattern: `([^\s:]+)( *)(:)( *)([^\r\n]+)(\r?\n|\Z)`, Type: chroma.EmitterFunc(httpHeaderBlock), Mutator: nil},
			{Pattern: `([\t ]+)([^\r\n]+)(\r?\n|\Z)`, Type: chroma.EmitterFunc(httpContinuousHeaderBlock), Mutator: nil},
			{Pattern: `\r?\n`, Type: chroma.Text, Mutator: chroma.Push("content")},
		},
		"content": {
			{Pattern: `.+`, Type: chroma.EmitterFunc(httpContentBlock), Mutator: nil},
		},
	}
}

func httpContentBlock(groups []string, state *chroma.LexerState) chroma.Iterator {
	tokens := []chroma.Token{
		{Type: chroma.Generic, Value: groups[0]},
	}
	return chroma.Literator(tokens...)
}

func httpHeaderBlock(groups []string, state *chroma.LexerState) chroma.Iterator {
	tokens := []chroma.Token{
		{Type: chroma.Name, Value: groups[1]},
		{Type: chroma.Text, Value: groups[2]},
		{Type: chroma.Operator, Value: groups[3]},
		{Type: chroma.Text, Value: groups[4]},
		{Type: chroma.Literal, Value: groups[5]},
		{Type: chroma.Text, Value: groups[6]},
	}
	return chroma.Literator(tokens...)
}

func httpContinuousHeaderBlock(groups []string, state *chroma.LexerState) chroma.Iterator {
	tokens := []chroma.Token{
		{Type: chroma.Text, Value: groups[1]},
		{Type: chroma.Literal, Value: groups[2]},
		{Type: chroma.Text, Value: groups[3]},
	}
	return chroma.Literator(tokens...)
}

func httpBodyContentTypeLexer(lexer chroma.Lexer) chroma.Lexer { return &httpBodyContentTyper{lexer} }

type httpBodyContentTyper struct {
	chroma.Lexer
}

func (d *httpBodyContentTyper) Tokenise(options *chroma.TokeniseOptions, text string) (chroma.Iterator, error) { // nolint: gocognit
	var contentType string
	var isContentType bool
	var subIterator chroma.Iterator

	it, err := d.Lexer.Tokenise(options, text)
	if err != nil {
		return nil, err
	}

	return func() chroma.Token {
		token := it()

		if token == chroma.EOF {
			if subIterator != nil {
				return subIterator()
			}
			return chroma.EOF
		}

		switch {
		case token.Type == chroma.Name && strings.ToLower(token.Value) == "content-type":
			{
				isContentType = true
			}
		case token.Type == chroma.Literal && isContentType:
			{
				isContentType = false
				contentType = strings.TrimSpace(token.Value)
				pos := strings.Index(contentType, ";")
				if pos > 0 {
					contentType = strings.TrimSpace(contentType[:pos])
				}
			}
		case token.Type == chroma.Generic && contentType != "":
			{
				lexer := MatchMimeType(contentType)

				// application/calendar+xml can be treated as application/xml
				// if there's not a better match.
				if lexer == nil && strings.Contains(contentType, "+") {
					slashPos := strings.Index(contentType, "/")
					plusPos := strings.LastIndex(contentType, "+")
					contentType = contentType[:slashPos+1] + contentType[plusPos+1:]
					lexer = MatchMimeType(contentType)
				}

				if lexer == nil {
					token.Type = chroma.Text
				} else {
					subIterator, err = lexer.Tokenise(nil, token.Value)
					if err != nil {
						panic(err)
					}
					return subIterator()
				}
			}
		}
		return token
	}, nil
}
