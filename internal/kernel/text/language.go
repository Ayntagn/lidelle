package text

import (
	"bytes"
	"encoding/json"
	"path/filepath"
	"strings"
)

type LanguageID string

const (
	Go         LanguageID = "go"
	JSON       LanguageID = "json"
	JSONC      LanguageID = "jsonc"
	Markdown   LanguageID = "markdown"
	Swift      LanguageID = "swift"
	Rust       LanguageID = "rust"
	TypeScript LanguageID = "typescript"
	TSX        LanguageID = "tsx"
	JavaScript LanguageID = "javascript"
	JSX        LanguageID = "jsx"
	Python     LanguageID = "python"
	C          LanguageID = "c"
	CPP        LanguageID = "cpp"
	ObjectiveC LanguageID = "objective-c"
	Shell      LanguageID = "shell"
	YAML       LanguageID = "yaml"
	TOML       LanguageID = "toml"
	HTML       LanguageID = "html"
	XML        LanguageID = "xml"
	CSS        LanguageID = "css"
	SCSS       LanguageID = "scss"
	SQL        LanguageID = "sql"
	TeX        LanguageID = "tex"
	CSV        LanguageID = "csv"
	TSV        LanguageID = "tsv"
	SVG        LanguageID = "svg"
	PDF        LanguageID = "pdf"
	Image      LanguageID = "image"
	Plaintext  LanguageID = "plaintext"
	Java       LanguageID = "java"
	Kotlin     LanguageID = "kotlin"
	CSharp     LanguageID = "csharp"
	Zig        LanguageID = "zig"
	Ruby       LanguageID = "ruby"
	Lua        LanguageID = "lua"
	Makefile   LanguageID = "makefile"
	Dockerfile LanguageID = "dockerfile"
	CMake      LanguageID = "cmake"
	Just       LanguageID = "just"
	INI        LanguageID = "ini"
	Diff       LanguageID = "diff"
	Protobuf   LanguageID = "protobuf"
	GraphQL    LanguageID = "graphql"
	HCL        LanguageID = "hcl"
	Nginx      LanguageID = "nginx"
)

var filenames = map[string]LanguageID{
	"makefile": Makefile, "gnumakefile": Makefile, "bsdmakefile": Makefile,
	"dockerfile": Dockerfile, "containerfile": Dockerfile,
	"cmakelists.txt": CMake, "justfile": Just, ".justfile": Just,
	"brewfile": Ruby, "podfile": Ruby, "gemfile": Ruby, "rakefile": Ruby, "vagrantfile": Ruby,
	"nginx.conf": Nginx, "nginx.conf.default": Nginx, "mime.types": Nginx,
	".gitignore": INI, ".gitattributes": INI, ".gitconfig": INI, ".editorconfig": INI, ".npmrc": INI,
	".bashrc": Shell, ".bash_profile": Shell, ".bash_login": Shell, ".profile": Shell,
	".zshrc": Shell, ".zprofile": Shell, ".zshenv": Shell, ".zlogin": Shell, ".env": Shell,
}

var extensions = map[string]LanguageID{
	".go": Go, ".json": JSON, ".jsonc": JSONC, ".jsonl": JSONC, ".ndjson": JSONC,
	".md": Markdown, ".markdown": Markdown, ".mdx": Markdown, ".mkd": Markdown,
	".swift": Swift, ".rs": Rust, ".ts": TypeScript, ".mts": TypeScript, ".cts": TypeScript, ".tsx": TSX,
	".js": JavaScript, ".mjs": JavaScript, ".cjs": JavaScript, ".jsx": JSX, ".py": Python, ".pyw": Python,
	".c": C, ".h": C, ".cpp": CPP, ".hpp": CPP, ".cc": CPP, ".cxx": CPP, ".hxx": CPP,
	".hh": CPP, ".c++": CPP, ".h++": CPP, ".m": ObjectiveC, ".mm": ObjectiveC,
	".sh": Shell, ".bash": Shell, ".zsh": Shell, ".fish": Shell, ".ksh": Shell, ".bats": Shell,
	".yaml": YAML, ".yml": YAML, ".toml": TOML, ".html": HTML, ".htm": HTML, ".xhtml": HTML,
	".xml": XML, ".plist": XML, ".xsd": XML, ".xsl": XML, ".xslt": XML,
	".css": CSS, ".less": CSS, ".scss": SCSS, ".sass": SCSS, ".sql": SQL,
	".tex": TeX, ".latex": TeX, ".sty": TeX, ".cls": TeX, ".bib": TeX,
	".csv": CSV, ".tsv": TSV, ".tab": TSV, ".svg": SVG, ".pdf": PDF,
	".png": Image, ".jpeg": Image, ".jpg": Image, ".gif": Image, ".webp": Image, ".bmp": Image,
	".tif": Image, ".tiff": Image, ".heic": Image, ".heif": Image, ".avif": Image, ".ico": Image, ".icns": Image,
	".txt": Plaintext, ".text": Plaintext, ".log": Plaintext,
	".java": Java, ".kt": Kotlin, ".kts": Kotlin, ".cs": CSharp, ".csx": CSharp,
	".zig": Zig, ".zon": Zig, ".rb": Ruby, ".ru": Ruby, ".gemspec": Ruby, ".rake": Ruby, ".lua": Lua,
	".mk": Makefile, ".mak": Makefile, ".dockerfile": Dockerfile, ".containerfile": Dockerfile,
	".cmake": CMake, ".just": Just, ".ini": INI, ".cfg": INI, ".conf": INI, ".editorconfig": INI, ".desktop": INI,
	".diff": Diff, ".patch": Diff, ".proto": Protobuf, ".graphql": GraphQL, ".gql": GraphQL, ".graphqls": GraphQL,
	".hcl": HCL, ".tf": HCL, ".tfvars": HCL, ".nginx": Nginx,
}

// DetectLanguage gives known names and extensions priority over content hints.
func DetectLanguage(path string, head []byte) LanguageID {
	name := strings.ToLower(filepath.Base(path))
	if lang := filenames[name]; lang != "" {
		return lang
	}
	if strings.HasPrefix(name, "dockerfile.") || strings.HasPrefix(name, "containerfile.") {
		return Dockerfile
	}
	if strings.HasPrefix(name, ".env.") {
		return Shell
	}
	ext := filepath.Ext(name)
	if lang := extensions[ext]; lang != "" {
		return lang
	}
	sample := bytes.TrimPrefix(head[:min(len(head), 4096)], []byte(utf8BOM))
	if bytes.HasPrefix(sample, []byte("#!")) {
		line, _, _ := bytes.Cut(sample[2:], []byte{'\n'})
		if lang := interpreter(string(line)); lang != "" {
			return lang
		}
	}
	switch {
	case bytes.HasPrefix(sample, []byte("%PDF-")):
		return PDF
	case bytes.HasPrefix(sample, []byte("\x89PNG\r\n\x1a\n")), bytes.HasPrefix(sample, []byte("\xff\xd8\xff")),
		bytes.HasPrefix(sample, []byte("GIF87a")), bytes.HasPrefix(sample, []byte("GIF89a")),
		len(sample) >= 12 && string(sample[:4]) == "RIFF" && string(sample[8:12]) == "WEBP":
		return Image
	}
	if ext == "" {
		trimmed := bytes.TrimSpace(sample)
		lower := bytes.ToLower(trimmed)
		switch {
		case bytes.HasPrefix(lower, []byte("<!doctype html")), bytes.HasPrefix(lower, []byte("<html")):
			return HTML
		case bytes.HasPrefix(lower, []byte("<svg")):
			return SVG
		case bytes.HasPrefix(lower, []byte("<?xml")):
			return XML
		case bytes.HasPrefix(trimmed, []byte("diff --git ")):
			return Diff
		case len(trimmed) > 0 && (trimmed[0] == '{' || trimmed[0] == '[') && json.Valid(trimmed):
			return JSON
		}
	}
	return Plaintext
}

func interpreter(line string) LanguageID {
	words := strings.Fields(line)
	if len(words) == 0 {
		return ""
	}
	cmd := filepath.Base(words[0])
	if cmd == "env" {
		cmd = ""
		for i := 1; i < len(words); i++ {
			word := strings.Trim(words[i], "'\"")
			switch {
			case word == "-u" || word == "--unset" || word == "-C" || word == "--chdir":
				i++
				continue
			case word == "--":
				if i+1 < len(words) {
					cmd = filepath.Base(words[i+1])
				}
			case strings.HasPrefix(word, "--split-string="):
				cmd = filepath.Base(strings.Trim(strings.TrimPrefix(word, "--split-string="), "'\""))
			case strings.HasPrefix(word, "-") || strings.Contains(word, "="):
				continue
			default:
				cmd = filepath.Base(word)
			}
			break
		}
	}
	switch cmd {
	case "sh", "bash", "dash", "zsh", "ksh", "fish", "ash":
		return Shell
	case "node", "nodejs", "bun", "deno":
		return JavaScript
	case "tsx", "ts-node":
		return TypeScript
	case "swift":
		return Swift
	case "ruby", "jruby":
		return Ruby
	case "luajit":
		return Lua
	case "kotlin", "kotlinc":
		return Kotlin
	case "csx", "csi":
		return CSharp
	}
	for _, prefix := range []string{"python", "pypy", "lua"} {
		if suffix, ok := strings.CutPrefix(cmd, prefix); ok && strings.Trim(suffix, "0123456789.") == "" {
			if prefix == "lua" {
				return Lua
			}
			return Python
		}
	}
	return ""
}
