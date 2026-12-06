// Package lexers contains the Chroma v2.27.0 lexers with a generated
// configuration index. Rule files are opened only when their lexer is used.
package lexers

import (
	"embed"
	"sync"

	"github.com/alecthomas/chroma/v2"
)

//go:embed embedded/*.xml
var embedded embed.FS

//go:generate go run ./internal/index

type xmlEntry struct {
	path         string
	config       chroma.Config
	analysis     []chroma.RegexConfig
	analyseFirst bool
}

type xmlLexer struct {
	config   chroma.Config
	load     func() *chroma.RegexLexer
	registry *chroma.LexerRegistry
	analyser func(string) float32
}

func newXMLLexer(entry *xmlEntry) *xmlLexer {
	l := &xmlLexer{config: entry.config}
	if entry.analysis != nil {
		l.config.Analyse = &chroma.AnalyseConfig{Regexes: entry.analysis, First: entry.analyseFirst}
	}
	l.load = sync.OnceValue(func() *chroma.RegexLexer {
		grammar := chroma.MustNewXMLLexer(embedded, entry.path)
		grammar.SetRegistry(l.registry)
		return grammar
	})
	return l
}

func (l *xmlLexer) Config() *chroma.Config { return &l.config }

func (l *xmlLexer) Tokenise(opts *chroma.TokeniseOptions, text string) (chroma.Iterator, error) {
	return l.load().Tokenise(opts, text)
}

func (l *xmlLexer) SetRegistry(registry *chroma.LexerRegistry) chroma.Lexer {
	l.registry = registry
	return l
}

func (l *xmlLexer) SetAnalyser(analyser func(string) float32) chroma.Lexer {
	l.analyser = analyser
	return l
}

func (l *xmlLexer) AnalyseText(text string) float32 {
	if l.analyser != nil {
		return l.analyser(text)
	}
	if l.config.Analyse != nil {
		return l.load().AnalyseText(text)
	}
	return 0
}

var builtins []chroma.Lexer

// Register adds a Go-defined lexer during package initialization.
func Register(lexer chroma.Lexer) chroma.Lexer {
	builtins = append(builtins, lexer)
	return lexer
}

// Registry resolves aliases and file patterns, including nested lexers.
func Registry() *chroma.LexerRegistry { return registry() }

var registry = sync.OnceValue(func() *chroma.LexerRegistry {
	reg := chroma.NewLexerRegistry()
	for i := range xmlIndex {
		reg.Register(newXMLLexer(&xmlIndex[i]))
	}
	for _, lexer := range builtins {
		reg.Register(lexer)
	}
	setDNSAnalyser(reg)
	setMySQLAnalyser(reg)
	setZedAnalyser(reg)
	return reg
})

func Get(name string) chroma.Lexer { return Registry().Get(name) }

func Match(filename string) chroma.Lexer { return Registry().Match(filename) }

func MatchMimeType(mimeType string) chroma.Lexer { return Registry().MatchMimeType(mimeType) }
