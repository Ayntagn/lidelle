package syntax

import (
	"strings"

	"lidelle/internal/kernel/text"
)

type delimiter struct {
	open, close                         string
	kind                                TokenKind
	multiline, escapes, nested, doubled bool
}

type dialect struct {
	comments         []string
	delimiters       []delimiter
	words            map[string]TokenKind
	foldCase, markup bool
}

var (
	quoted = []delimiter{
		{open: "\"", close: "\"", kind: TokenString, escapes: true},
		{open: "'", close: "'", kind: TokenString, escapes: true},
	}
	cBlock     = delimiter{open: "/*", close: "*/", kind: TokenComment, multiline: true}
	nestedC    = delimiter{open: "/*", close: "*/", kind: TokenComment, multiline: true, nested: true}
	doubleLine = delimiter{open: "\"\"\"", close: "\"\"\"", kind: TokenString, multiline: true, escapes: true}
	singleLine = delimiter{open: "'''", close: "'''", kind: TokenRawString, multiline: true}
	backticks  = delimiter{open: "`", close: "`", kind: TokenRawString, multiline: true, escapes: true}
)

func codeWords(keywords, types string) map[string]TokenKind {
	result := map[string]TokenKind{"true": TokenBool, "false": TokenBool, "null": TokenNull}
	for word := range strings.FieldsSeq(keywords) {
		result[word] = TokenKeyword
	}
	for word := range strings.FieldsSeq(types) {
		result[word] = TokenBuiltinType
	}
	return result
}

func cLike(comment delimiter, keywords, types string, literals ...delimiter) dialect {
	rules := append([]delimiter{comment}, literals...)
	return dialect{comments: []string{"//"}, delimiters: append(rules, quoted...), words: codeWords(keywords, types)}
}

func hashComments(keywords, types string, literals ...delimiter) dialect {
	return dialect{comments: []string{"#"}, delimiters: append(literals, quoted...), words: codeWords(keywords, types)}
}

var (
	cDialect = cLike(cBlock,
		"auto break case const continue default do else enum extern for goto if inline register restrict return sizeof static struct switch typedef union volatile while _Alignas _Alignof _Atomic _Generic _Static_assert _Thread_local",
		"bool char double float int long short signed unsigned void size_t")
	cppDialect = cLike(cBlock,
		"alignas alignof auto break case catch class const consteval constexpr constinit continue decltype default delete do else enum explicit export extern for friend goto if inline mutable namespace new noexcept operator private protected public register requires return sizeof static struct switch template this throw try typedef typename union using virtual volatile while concept co_await co_return co_yield",
		"bool char char8_t char16_t char32_t double float int long short signed unsigned void wchar_t size_t")
	swiftDialect = cLike(nestedC,
		"actor as associatedtype async await break case catch class continue defer deinit do else enum extension fallthrough for func guard if import in init inout is let nonisolated operator private fileprivate public internal open package protocol repeat return self Self some any static struct subscript super switch throw throws try typealias var where while",
		"Any AnyObject Bool Character Double Float Int Int8 Int16 Int32 Int64 String UInt UInt8 UInt16 UInt32 UInt64 Void", doubleLine)
	rustDialect = cLike(nestedC,
		"as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait type unsafe use where while",
		"bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 usize")
	jsKeywords = "as async await break case catch class const continue debugger default delete do else export extends finally for from function get if import in instanceof let new of return set static super switch this throw try typeof var void while with yield"
	jsDialect  = cLike(cBlock, jsKeywords, "", backticks)
	tsDialect  = cLike(cBlock, jsKeywords+" abstract declare enum implements infer interface is keyof module namespace never override private protected public readonly satisfies type unknown",
		"any bigint boolean number object string symbol undefined void", backticks)
	pythonDialect = hashComments(
		"and as assert async await break case class continue def del elif else except finally for from global if import in is lambda match nonlocal not or pass raise return try while with yield",
		"bool bytes dict float int list object set str tuple type", doubleLine, delimiter{open: "'''", close: "'''", kind: TokenString, multiline: true, escapes: true})
	shellDialect = dialect{
		comments: []string{"#"},
		delimiters: []delimiter{
			{open: "'", close: "'", kind: TokenRawString, multiline: true},
			{open: "\"", close: "\"", kind: TokenString, multiline: true, escapes: true},
			backticks,
		},
		words: codeWords("case coproc do done elif else esac export fi for function if in local readonly return select then time trap until while", ""),
	}
	yamlDialect = dialect{
		comments: []string{"#"},
		delimiters: []delimiter{
			{open: "'", close: "'", kind: TokenString, multiline: true, doubled: true},
			{open: "\"", close: "\"", kind: TokenString, multiline: true, escapes: true},
		},
		words: codeWords("", ""),
	}
	tomlDialect   = hashComments("", "", doubleLine, singleLine, delimiter{open: "'", close: "'", kind: TokenRawString})
	markupDialect = dialect{
		markup:     true,
		delimiters: []delimiter{{open: "<!--", close: "-->", kind: TokenComment, multiline: true}, {open: "<![CDATA[", close: "]]>", kind: TokenRawString, multiline: true}},
	}
	cssDialect  = dialect{delimiters: append([]delimiter{cBlock}, quoted...)}
	scssDialect = cLike(cBlock, "if else for each while function mixin include return use forward", "")
	sqlDialect  = dialect{
		comments: []string{"--"}, foldCase: true,
		delimiters: []delimiter{
			cBlock,
			{open: "'", close: "'", kind: TokenString, multiline: true, doubled: true},
			{open: "\"", close: "\"", kind: TokenIdentifier, multiline: true, doubled: true},
			backticks,
		},
		words: codeWords("add all alter and as asc between by case check column constraint create cross database default delete desc distinct drop else end exists foreign from full group having in index inner insert into is join key left like limit not offset on or order outer primary references returning right select set table then union unique update using values view when where with",
			"bigint bool boolean date decimal double float int integer numeric real text time timestamp varchar"),
	}
	texDialect    = dialect{comments: []string{"%"}}
	jsoncDialect  = cLike(cBlock, "", "")
	hashDialect   = hashComments("", "")
	dockerDialect = dialect{
		comments: []string{"#"}, delimiters: quoted, foldCase: true,
		words: codeWords("add arg cmd copy entrypoint env expose from healthcheck label onbuild run shell stopsignal user volume workdir", ""),
	}
	luaDialect = dialect{
		comments: []string{"--"}, delimiters: append([]delimiter{
			{open: "--[[", close: "]]", kind: TokenComment, multiline: true},
			{open: "[[", close: "]]", kind: TokenRawString, multiline: true},
		}, quoted...),
		words: codeWords("and break do else elseif end for function goto if in local nil not or repeat return then until while", ""),
	}
)

func dialectFor(language text.LanguageID) dialect {
	switch language {
	case text.C, text.ObjectiveC:
		return cDialect
	case text.CPP, text.Java, text.Kotlin, text.CSharp, text.Zig:
		return cppDialect
	case text.Swift:
		return swiftDialect
	case text.Rust:
		return rustDialect
	case text.JavaScript, text.JSX:
		return jsDialect
	case text.TypeScript, text.TSX:
		return tsDialect
	case text.Python:
		return pythonDialect
	case text.Shell:
		return shellDialect
	case text.YAML:
		return yamlDialect
	case text.TOML:
		return tomlDialect
	case text.HTML, text.XML, text.SVG:
		return markupDialect
	case text.CSS:
		return cssDialect
	case text.SCSS:
		return scssDialect
	case text.SQL:
		return sqlDialect
	case text.TeX:
		return texDialect
	case text.Dockerfile:
		return dockerDialect
	case text.Lua:
		return luaDialect
	case text.JSONC, text.Protobuf:
		return jsoncDialect
	default:
		return hashDialect
	}
}
