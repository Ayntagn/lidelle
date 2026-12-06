package lexers

import (
	"github.com/alecthomas/chroma/v2" // nolint
)

// Matcher token stub for docs, or
// Named matcher: @name, or
// Path matcher: /foo, or
// Wildcard path matcher: *
// nolint: gosec
var caddyfileMatcherTokenRegexp = `(\[\<matcher\>\]|@[^\s]+|/[^\s]+|\*)`

// Comment at start of line, or
// Comment preceded by whitespace
var caddyfileCommentRegexp = `(^|\s+)#.*\n`

// caddyfileCommon are the rules common to both of the lexer variants
func caddyfileCommonRules() chroma.Rules {
	return chroma.Rules{
		"site_block_common": {chroma.
			Include("site_body"), // Any other directive
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("directive")}, chroma.
				Include("base"),
		},
		"site_body": {
			// Import keyword
			{Pattern: `\b(import|invoke)\b( [^\s#]+)`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text), Mutator: chroma.Push("subdirective")},
			// Matcher definition
			{Pattern: `@[^\s]+(?=\s)`, Type: chroma.NameDecorator, Mutator: chroma.Push("matcher")},
			// Matcher token stub for docs
			{Pattern: `\[\<matcher\>\]`, Type: chroma.NameDecorator, Mutator: chroma.Push("matcher")},
			// These cannot have matchers but may have things that look like
			// matchers in their arguments, so we just parse as a subdirective.
			{Pattern: `\b(try_files|tls|log|bind)\b`, Type: chroma.Keyword, Mutator: chroma.Push("subdirective")},
			// These are special, they can nest more directives
			{Pattern: `\b(handle_errors|handle_path|handle_response|replace_status|handle|route)\b`, Type: chroma.Keyword, Mutator: chroma.Push("nested_directive")},
			// uri directive has special syntax
			{Pattern: `\b(uri)\b`, Type: chroma.Keyword, Mutator: chroma.Push("uri_directive")},
		},
		"matcher": {
			{Pattern: `\{`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			// Not can be one-liner
			{Pattern: `not`, Type: chroma.Keyword, Mutator: chroma.Push("deep_not_matcher")}, chroma.
				// Heredoc for CEL expression
				Include("heredoc"), // Backtick for CEL expression
			{Pattern: "`", Type: chroma.StringBacktick, Mutator: chroma.Push("backticks")},
			// Any other same-line matcher
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("arguments")},
			// Terminators
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(1)},
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
				Include("base"),
		},
		"block": {
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(2)},
			// Using double quotes doesn't stop at spaces
			{Pattern: `"`, Type: chroma.StringDouble, Mutator: chroma.Push("double_quotes")},
			// Using backticks doesn't stop at spaces
			{Pattern: "`", Type: chroma.StringBacktick, Mutator: chroma.Push("backticks")},
			// Not can be one-liner
			{Pattern: `not`, Type: chroma.Keyword, Mutator: chroma.Push("not_matcher")}, chroma.
				// Directives & matcher definitions
				Include("site_body"), // Any directive
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("subdirective")}, chroma.
				Include("base"),
		},
		"nested_block": {
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(2)},
			// Using double quotes doesn't stop at spaces
			{Pattern: `"`, Type: chroma.StringDouble, Mutator: chroma.Push("double_quotes")},
			// Using backticks doesn't stop at spaces
			{Pattern: "`", Type: chroma.StringBacktick, Mutator: chroma.Push("backticks")},
			// Not can be one-liner
			{Pattern: `not`, Type: chroma.Keyword, Mutator: chroma.Push("not_matcher")}, chroma.
				// Directives & matcher definitions
				Include("site_body"), // Any other subdirective
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("directive")}, chroma.
				Include("base"),
		},
		"not_matcher": {
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(2)},
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("arguments")},
			{Pattern: `\s+`, Type: chroma.Text, Mutator: nil},
		},
		"deep_not_matcher": {
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(2)},
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("deep_subdirective")},
			{Pattern: `\s+`, Type: chroma.Text, Mutator: nil},
		},
		"directive": {
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			{Pattern: caddyfileMatcherTokenRegexp, Type: chroma.NameDecorator, Mutator: chroma.Push("arguments")},
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: chroma.Pop(1)},
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(1)}, chroma.
				Include("base"),
		},
		"nested_directive": {
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("nested_block")},
			{Pattern: caddyfileMatcherTokenRegexp, Type: chroma.NameDecorator, Mutator: chroma.Push("nested_arguments")},
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: chroma.Pop(1)},
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(1)}, chroma.
				Include("base"),
		},
		"subdirective": {
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: chroma.Pop(1)},
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(1)}, chroma.
				Include("base"),
		},
		"arguments": {
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: chroma.Pop(2)},
			{Pattern: `\\\n`, Type: chroma.Text, Mutator: nil}, // Skip escaped newlines
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(2)}, chroma.
				Include("base"),
		},
		"nested_arguments": {
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("nested_block")},
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: chroma.Pop(2)},
			{Pattern: `\\\n`, Type: chroma.Text, Mutator: nil}, // Skip escaped newlines
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(2)}, chroma.
				Include("base"),
		},
		"deep_subdirective": {
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: chroma.Pop(3)},
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(3)}, chroma.
				Include("base"),
		},
		"uri_directive": {
			{Pattern: `\{(?=\s)`, Type: chroma.Punctuation, Mutator: chroma.Push("block")},
			{Pattern: caddyfileMatcherTokenRegexp, Type: chroma.NameDecorator, Mutator: nil},
			{Pattern: `(strip_prefix|strip_suffix|replace|path_regexp)`, Type: chroma.NameConstant, Mutator: chroma.Push("arguments")},
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: chroma.Pop(1)},
			{Pattern: `\s*\n`, Type: chroma.Text, Mutator: chroma.Pop(1)}, chroma.
				Include("base"),
		},
		"double_quotes": {chroma.
			Include("placeholder"), {Pattern: `\\"`, Type: chroma.StringDouble, Mutator: nil},
			{Pattern: `[^"]`, Type: chroma.StringDouble, Mutator: nil},
			{Pattern: `"`, Type: chroma.StringDouble, Mutator: chroma.Pop(1)},
		},
		"backticks": {chroma.
			Include("placeholder"), {Pattern: "\\\\`", Type: chroma.StringBacktick, Mutator: nil},
			{Pattern: "[^`]", Type: chroma.StringBacktick, Mutator: nil},
			{Pattern: "`", Type: chroma.StringBacktick, Mutator: chroma.Pop(1)},
		},
		"optional": {
			// Docs syntax for showing optional parts with [ ]
			{Pattern: `\[`, Type: chroma.Punctuation, Mutator: chroma.Push("optional")}, chroma.
				Include("name_constants"), {Pattern: `\|`, Type: chroma.Punctuation, Mutator: nil},
			{Pattern: `[^\[\]\|]+`, Type: chroma.String, Mutator: nil},
			{Pattern: `\]`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
		},
		"heredoc": {
			{Pattern: `(<<([a-zA-Z0-9_-]+))(\n(.*|\n)*)(\s*)(\2)`, Type: chroma.ByGroups(chroma.StringHeredoc, nil, chroma.String, chroma.String, chroma.String, chroma.StringHeredoc), Mutator: nil},
		},
		"name_constants": {
			{Pattern: `\b(most_recently_modified|largest_size|smallest_size|first_exist|internal|disable_redirects|ignore_loaded_certs|disable_certs|private_ranges|first|last|before|after|on|off)\b(\||(?=\]|\s|$))`, Type: chroma.ByGroups(chroma.NameConstant, chroma.Punctuation), Mutator: nil},
		},
		"placeholder": {
			// Placeholder with dots, colon for default value, brackets for args[0:]
			{Pattern: `\{[\w+.\[\]\:\$-]+\}`, Type: chroma.StringEscape, Mutator: nil},
			// Handle opening brackets with no matching closing one
			{Pattern: `\{[^\}\s]*\b`, Type: chroma.String, Mutator: nil},
		},
		"base": {
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: nil},
			{Pattern: `\[\<matcher\>\]`, Type: chroma.NameDecorator, Mutator: nil}, chroma.
				Include("name_constants"), chroma.
				Include("heredoc"), {Pattern: `(https?://)?([a-z0-9.-]+)(:)([0-9]+)([^\s]*)`, Type: chroma.ByGroups(chroma.Name, chroma.Name, chroma.Punctuation, chroma.NumberInteger, chroma.Name), Mutator: nil},
			{Pattern: `\[`, Type: chroma.Punctuation, Mutator: chroma.Push("optional")},
			{Pattern: "`", Type: chroma.StringBacktick, Mutator: chroma.Push("backticks")},
			{Pattern: `"`, Type: chroma.StringDouble, Mutator: chroma.Push("double_quotes")}, chroma.
				Include("placeholder"), {Pattern: `[a-z-]+/[a-z-+]+`, Type: chroma.String, Mutator: nil},
			{Pattern: `[0-9]+([smhdk]|ns|us|µs|ms)?\b`, Type: chroma.NumberInteger, Mutator: nil},
			{Pattern: `[^\s\n#\{]+`, Type: chroma.String, Mutator: nil},
			{Pattern: `/[^\s#]*`, Type: chroma.Name, Mutator: nil},
			{Pattern: `\s+`, Type: chroma.Text, Mutator: nil},
		},
	}
}

// Caddyfile lexer.
var Caddyfile = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:      "Caddyfile",
		Aliases:   []string{"caddyfile", "caddy"},
		Filenames: []string{"Caddyfile*"},
		MimeTypes: []string{},
	},
	caddyfileRules,
))

func caddyfileRules() chroma.Rules {
	return chroma.Rules{
		"root": {
			{Pattern: caddyfileCommentRegexp, Type: chroma.CommentSingle, Mutator: nil},
			// Global options block
			{Pattern: `^\s*(\{)\s*$`, Type: chroma.ByGroups(chroma.Punctuation), Mutator: chroma.Push("globals")},
			// Top level import
			{Pattern: `(import)(\s+)([^\s]+)`, Type: chroma.ByGroups(chroma.Keyword, chroma.Text, chroma.NameVariableMagic), Mutator: nil},
			// Snippets
			{Pattern: `(&?\([^\s#]+\))(\s*)(\{)`, Type: chroma.ByGroups(chroma.NameVariableAnonymous, chroma.Text, chroma.Punctuation), Mutator: chroma.Push("snippet")},
			// Site label
			{Pattern: `[^#{(\s,]+`, Type: chroma.GenericHeading, Mutator: chroma.Push("label")},
			// Site label with placeholder
			{Pattern: `\{[\w+.\[\]\:\$-]+\}`, Type: chroma.StringEscape, Mutator: chroma.Push("label")},
			{Pattern: `\s+`, Type: chroma.Text, Mutator: nil},
		},
		"globals": {
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)},
			// Global options are parsed as subdirectives (no matcher)
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("subdirective")}, chroma.
				Include("base"),
		},
		"snippet": {
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(1)}, chroma.
				Include("site_body"), // Any other directive
			{Pattern: `[^\s#]+`, Type: chroma.Keyword, Mutator: chroma.Push("directive")}, chroma.
				Include("base"),
		},
		"label": {
			// Allow multiple labels, comma separated, newlines after
			// a comma means another label is coming
			{Pattern: `,\s*\n?`, Type: chroma.Text, Mutator: nil},
			{Pattern: ` `, Type: chroma.Text, Mutator: nil}, chroma.
				// Site label with placeholder
				Include("placeholder"), // Site label
			{Pattern: `[^#{(\s,]+`, Type: chroma.GenericHeading, Mutator: nil},
			// Comment after non-block label (hack because comments end in \n)
			{Pattern: `#.*\n`, Type: chroma.CommentSingle, Mutator: chroma.Push("site_block")},
			// Note: if \n, we'll never pop out of the site_block, it's valid
			{Pattern: `\{(?=\s)|\n`, Type: chroma.Punctuation, Mutator: chroma.Push("site_block")},
		},
		"site_block": {
			{Pattern: `\}`, Type: chroma.Punctuation, Mutator: chroma.Pop(2)}, chroma.
				Include("site_block_common"),
		},
	}.Merge(caddyfileCommonRules())
}

// Caddyfile directive-only lexer.
var CaddyfileDirectives = Register(chroma.MustNewLexer(
	&chroma.Config{
		Name:      "Caddyfile Directives",
		Aliases:   []string{"caddyfile-directives", "caddyfile-d", "caddy-d"},
		Filenames: []string{},
		MimeTypes: []string{},
	},
	caddyfileDirectivesRules,
))

func caddyfileDirectivesRules() chroma.Rules {
	return chroma.Rules{
		// Same as "site_block" in Caddyfile
		"root": {chroma.
			Include("site_block_common"),
		},
	}.Merge(caddyfileCommonRules())
}
