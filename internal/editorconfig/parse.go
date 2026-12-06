package editorconfig

import (
	"strconv"
	"strings"
)

// Toggle distinguishes an absent property from an explicit true or false.
type Toggle uint8

const (
	Default Toggle = iota
	On
	Off
)

// Properties holds the EditorConfig settings applicable to one file.
// IndentSize is zero when unset and IndentTab when it follows the tab width.
type Properties struct {
	IndentStyle            string
	IndentSize             int
	TabWidth               int
	EndOfLine              string
	Charset                string
	TrimTrailingWhitespace Toggle
	InsertFinalNewline     Toggle
}

const IndentTab = -1

type property int

const (
	indentStyle property = iota
	indentSize
	tabWidth
	endOfLine
	charset
	trimTrailingWhitespace
	insertFinalNewline
	propertyCount
)

const unset = "unset"

type pairs [propertyCount]string

// parse keeps the latest valid value of each supported property from sections
// that match rel, a slash-separated path relative to this file's directory.
func parse(data, rel string) (p pairs, root bool) {
	preamble, match := true, false
	for raw := range strings.SplitSeq(strings.TrimPrefix(data, "\ufeff"), "\n") {
		line := strings.TrimSpace(raw)
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if line[0] == '[' && line[len(line)-1] == ']' && len(line) >= 2 {
			preamble, match = false, matches(line[1:len(line)-1], rel)
			continue
		}
		if !preamble && !match {
			continue
		}
		key, value, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		key = strings.ToLower(strings.TrimSpace(key))
		value = strings.ToLower(strings.TrimSpace(value))
		if preamble {
			switch {
			case key == "root" && value == "true":
				root = true
			case key == "root" && value == "false":
				root = false
			}
			continue
		}
		if prop, ok := validPair(key, value); ok {
			p[prop] = value
		}
	}
	return p, root
}

func validPair(key, value string) (property, bool) {
	switch key {
	case "indent_style":
		return indentStyle, value == unset || value == "tab" || value == "space"
	case "indent_size":
		return indentSize, value == unset || value == "tab" || width(value) > 0
	case "tab_width":
		return tabWidth, value == unset || width(value) > 0
	case "end_of_line":
		return endOfLine, value == unset || value == "lf" || value == "crlf" || value == "cr"
	case "charset":
		switch value {
		case unset, "utf-8", "utf-8-bom", "utf-16le", "utf-16be", "latin1":
			return charset, true
		}
	case "trim_trailing_whitespace":
		return trimTrailingWhitespace, value == unset || toggle(value) != Default
	case "insert_final_newline":
		return insertFinalNewline, value == unset || toggle(value) != Default
	}
	return 0, false
}

func width(value string) int {
	// Bound padding, tab-stop measurements, and other changes these values
	// can make to the editor.
	n, err := strconv.ParseUint(value, 10, 8)
	if err != nil {
		return 0
	}
	return int(n)
}

func toggle(s string) Toggle {
	switch s {
	case "true":
		return On
	case "false":
		return Off
	}
	return Default
}

func (p pairs) properties() Properties {
	for i, value := range p {
		if value == unset {
			p[i] = ""
		}
	}
	size := width(p[indentSize])
	if p[indentSize] == "tab" {
		size = IndentTab
	}
	return Properties{
		IndentStyle: p[indentStyle], IndentSize: size, TabWidth: width(p[tabWidth]),
		EndOfLine: p[endOfLine], Charset: p[charset],
		TrimTrailingWhitespace: toggle(p[trimTrailingWhitespace]),
		InsertFinalNewline:     toggle(p[insertFinalNewline]),
	}
}
