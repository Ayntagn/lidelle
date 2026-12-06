package main

import (
	"encoding/json"
	"io/fs"
	"path"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"lidelle/internal/keymap"
	"lidelle/locales"
)

// snippet is a code snippet in VS Code's format.
type snippet struct {
	name, prefix, description string
	body                      string
	source                    snippetSource
}

// snippetsFor are the snippets the plugins have for a language, and for
// every language, by prefix.
func snippetsFor(lang string) []snippet {
	if plugins == nil {
		return nil
	}
	var out []snippet
	for _, p := range plugins.enabled() {
		for _, sc := range p.Contributes.Snippets {
			if sc.Language != lang && sc.Language != "*" {
				continue
			}
			data, err := fs.ReadFile(p.FS(), path.Clean(sc.Path))
			if err != nil {
				continue
			}
			if parsed, err := parseSnippets(data, 0); err == nil {
				out = append(out, parsed...)
			}
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].prefix < out[j].prefix })
	return out
}

func parseSnippets(data []byte, limit int) ([]snippet, error) {
	var file map[string]struct {
		Prefix      json.RawMessage `json:"prefix"`
		Body        json.RawMessage `json:"body"`
		Description string          `json:"description"`
	}
	if err := json.Unmarshal(keymap.StripJSONC(data), &file); err != nil {
		return nil, err
	}
	names := make([]string, 0, len(file))
	for name := range file {
		names = append(names, name)
	}
	slices.Sort(names)
	var out []snippet
	for _, name := range names {
		s := file[name]
		body := strings.Join(stringsOf(s.Body), "\n")
		prefixes := stringsOf(s.Prefix)
		if len(prefixes) == 0 {
			prefixes = []string{name}
		}
		for _, prefix := range prefixes {
			out = append(out, snippet{name: name, prefix: prefix, description: s.Description, body: body, source: snippetPlugin})
			if limit > 0 && len(out) == limit {
				return out, nil
			}
		}
	}
	return out, nil
}

func stringsOf(raw json.RawMessage) []string {
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return []string{s}
	}
	var list []string
	json.Unmarshal(raw, &list)
	return list
}

// insertSnippet asks for a snippet of the document's language and puts it
// at the selection.
func (a *app) insertSnippet() {
	if a.loadsClosed || a.wave2bModalOpen() {
		return
	}
	d := a.textEditor()
	if d == nil {
		return
	}
	root, lang := a.root, languageOf(d.document)
	text := wave2bText()
	userDir, err := wave2bDataDir()
	if err != nil {
		a.tell(note{message: snippetReadFailure(text.SnippetUser, "snippets", err)})
	}
	list := localSnippets(root, userDir, lang, func(scope snippetSource, name string, err error) {
		a.tell(note{message: snippetReadFailure(scope.label(text), name, err)})
	})
	list = append(list, snippetsFor(lang)...)
	if len(list) == 0 {
		a.tell(note{message: locales.SnippetsNone(lang)})
		return
	}
	items := make([]pickItem, len(list))
	for i, s := range list {
		items[i] = pickItem{Label: s.prefix, Description: s.source.label(text) + " · " + s.name, Detail: s.description, Icon: "braces"}
	}
	a.openWave2BPicker(items, locales.SnippetsPlaceholder(), func(i int) {
		if i >= 0 && i < len(list) && a.root == root && a.activeEditor() == d {
			body := list[i].body
			a.focusColumn()
			a.queueEdit(d, func(d *editor) { expandSnippet(d, body, a.snippetVars(d)) })
		}
	})
}

// snippetVars are the values of a snippet's variables for an editor.
func (a *app) snippetVars(d *editor) map[string]string {
	snap := d.buf.Snapshot()
	s, e := min(d.sel[0], d.sel[1]), max(d.sel[0], d.sel[1])
	now := time.Now()
	base := filepath.Base(d.path)
	return map[string]string{
		"TM_SELECTED_TEXT":     snap.Slice(s, e),
		"SELECTION":            snap.Slice(s, e),
		"TM_FILENAME":          base,
		"TM_FILENAME_BASE":     strings.TrimSuffix(base, filepath.Ext(base)),
		"TM_DIRECTORY":         filepath.Dir(d.path),
		"TM_FILEPATH":          d.path,
		"TM_LINE_NUMBER":       strconv.Itoa(snap.LineAt(s) + 1),
		"WORKSPACE_FOLDER":     a.root,
		"CURRENT_YEAR":         now.Format("2006"),
		"CURRENT_YEAR_SHORT":   now.Format("06"),
		"CURRENT_MONTH":        now.Format("01"),
		"CURRENT_DATE":         now.Format("02"),
		"CURRENT_HOUR":         now.Format("15"),
		"CURRENT_MINUTE":       now.Format("04"),
		"CURRENT_SECOND":       now.Format("05"),
		"CURRENT_DAY_NAME":     now.Format("Monday"),
		"CURRENT_MONTH_NAME":   now.Format("January"),
		"LINE_COMMENT":         commentFor(d.document),
		"CURRENT_SECONDS_UNIX": strconv.FormatInt(now.Unix(), 10),
	}
}

// expandSnippet puts a snippet's body in place of the selection, indented
// as the caret's line is, with the first tab stop selected.
func expandSnippet(d *editor, body string, vars map[string]string) {
	s, e := min(d.sel[0], d.sel[1]), max(d.sel[0], d.sel[1])
	text, stops := snippetInsertion(d, body, vars, s)
	d.collapse()
	d.endSnippet()
	first := stops[firstSnippetStop(stops)]
	d.edit([2]int{first.from, first.to}, textEdit{s, e, text})
	d.startSnippet(stops)
}

func snippetInsertion(d *editor, body string, vars map[string]string, s int) (string, []snippetStop) {
	text, stops := snippetText(body, vars)
	snap := d.buf.Snapshot()
	ls, _ := snap.LineRange(snap.LineAt(s))
	indent := leading(snap.Slice(ls, s))
	unit := d.indent.unit()
	// Tabs of the body are the document's indentation, and its lines after
	// the first are indented as the caret's line.
	var b strings.Builder
	offsets := map[int]int{} // byte offset in text -> in the result
	for i, r := range text {
		offsets[i] = b.Len()
		switch r {
		case '\t':
			b.WriteString(unit)
		case '\n':
			b.WriteString("\n" + indent)
		default:
			b.WriteRune(r)
		}
	}
	offsets[len(text)] = b.Len()
	out := b.String()
	for i := range stops {
		stops[i].from = s + utf8.RuneCountInString(out[:offsets[stops[i].from]])
		stops[i].to = s + utf8.RuneCountInString(out[:offsets[stops[i].to]])
	}
	return out, stops
}

// snippetText is a snippet's body with its tab stops, placeholders,
// choices and variables made text, with every numbered range in bytes.
func snippetText(body string, vars map[string]string) (string, []snippetStop) {
	var b strings.Builder
	var stops []snippetStop
	var parse func(s string, depth int)
	parse = func(s string, depth int) {
		for i := 0; i < len(s); i++ {
			c := s[i]
			switch {
			case c == '\\' && i+1 < len(s) && strings.ContainsRune(`$}\,|`, rune(s[i+1])):
				b.WriteByte(s[i+1])
				i++
			case c == '$' && i+1 < len(s) && s[i+1] >= '0' && s[i+1] <= '9':
				j := i + 1
				for j < len(s) && s[j] >= '0' && s[j] <= '9' {
					j++
				}
				n, _ := strconv.Atoi(s[i+1 : j])
				stops = append(stops, snippetStop{number: n, from: b.Len(), to: b.Len(), nested: depth > 0})
				i = j - 1
			case c == '$' && i+1 < len(s) && s[i+1] == '{':
				end := matchBrace(s, i+1)
				if end < 0 {
					b.WriteByte(c)
					continue
				}
				inner := s[i+2 : end]
				i = end
				name, rest := inner, ""
				if k := strings.IndexAny(inner, ":|"); k >= 0 {
					name, rest = inner[:k], inner[k:]
				}
				if n, err := strconv.Atoi(name); err == nil {
					index := len(stops)
					stops = append(stops, snippetStop{number: n, from: b.Len(), to: b.Len(), nested: depth > 0})
					switch {
					case strings.HasPrefix(rest, ":"):
						parse(rest[1:], depth+1)
					case strings.HasPrefix(rest, "|"):
						choices := strings.TrimSuffix(strings.TrimPrefix(rest, "|"), "|")
						first, _, _ := strings.Cut(choices, ",")
						b.WriteString(first)
					}
					stops[index].to = b.Len()
					continue
				}
				if v, ok := vars[name]; ok && v != "" {
					b.WriteString(v)
				} else if strings.HasPrefix(rest, ":") {
					parse(rest[1:], depth)
				}
			case c == '$' && i+1 < len(s) && (s[i+1] == '_' || s[i+1] >= 'A' && s[i+1] <= 'Z'):
				j := i + 1
				for j < len(s) && (s[j] == '_' || s[j] >= 'A' && s[j] <= 'Z' || s[j] >= '0' && s[j] <= '9') {
					j++
				}
				b.WriteString(vars[s[i+1:j]])
				i = j - 1
			default:
				b.WriteByte(c)
			}
		}
	}
	parse(body, 0)
	return linkSnippetStops(b.String(), stops)
}

// matchBrace is where the brace that closes the one at open is, -1 for
// none.
func matchBrace(s string, open int) int {
	depth := 0
	for i := open; i < len(s); i++ {
		switch s[i] {
		case '\\':
			i++
		case '{':
			depth++
		case '}':
			depth--
			if depth == 0 {
				return i
			}
		}
	}
	return -1
}
