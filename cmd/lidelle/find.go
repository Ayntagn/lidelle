package main

import (
	"context"
	"fmt"
	"lidelle/internal/bg"
	"lidelle/locales"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// maxMatches is the most matches find counts.
const maxMatches = 20000

// findState is the find and replace widget of the editor.
type findState struct {
	open, replacing bool
	query, with     string
	matchCase, word bool
	regex           bool

	matches [][2]int // rune offsets in a rope, normalized bytes in a paged document
	cur     int      // the current match, -1 for none
	err     string

	// What the matches are of: the query and options, the document and
	// its version.
	key     string
	doc     int
	version uint64
	stale   bool
	re      *regexp.Regexp
	// pending is the version of the document pendingDoc that matches are
	// being found for in the background, 0 for none.
	pending    uint64
	pendingDoc int
	paged      bool
	stopScan   context.CancelFunc

	input      ui.Element
	field      *ui.TextAreaElement
	queryValue *ui.Signal[string]
	focusNext  bool
	// box is the find widget, whose bounds tell how far down the editor
	// it covers.
	box ui.Element
	// shook is when Return found no match, which shakes the box.
	shook  time.Time
	reveal bool // select the current match
	// countW is the width of the count of matches in the language
	// countFor: measured again only as it changes.
	countW   float32
	countFor string
	// lineH is the height of a line of the fields, measured once.
	lineH float32
}

func (f *findState) pattern() string {
	return fmt.Sprintf("%v|%v|%v|%s", f.matchCase, f.word, f.regex, f.query)
}

// openFind opens the find widget, with the selection's text as the query
// when it is short enough, on one line or several, and selects the query
// so typing replaces it.
func (a *app) openFind(replace bool) {
	if s := a.findTerminal(); s != nil {
		a.openTermFind(s)
		return
	}
	if v := a.activeViewer(); v != nil && !replace {
		switch {
		case v.pdf != nil:
			v.pdf.focusFind()
			return
		case v.hex != nil:
			v.hex.focusFind()
			return
		}
	}
	f := &a.find
	if v := a.activeDiff(); v != nil {
		// A diff finds in the lines it shows, which it cannot replace.
		if text := v.selectedText(); text != "" && !strings.Contains(text, "\n") && len(text) < 200 {
			f.query = text
		}
		f.open, f.replacing = true, false
		f.focusQuery()
		return
	}
	if d := a.activeEditor(); d != nil && d.preview != nil && d.preview.jsonl != nil {
		// A table finds the rows that hold the query.
		d.preview.jsonl.focusFind()
		return
	}
	if v := a.activeMarkdown(); v != nil && !replace {
		// A preview finds in its rendered text, which it cannot replace.
		a.findPreview = v.markdown
		f.open, f.replacing = true, false
		f.focusQuery()
		return
	}
	if d := a.textEditor(); d != nil {
		snap := d.buf.Snapshot()
		if d.paged != nil {
			snap = d.pagedView().buf.Snapshot()
		}
		if s, e := d.sel[0], d.sel[1]; s != e {
			s, e = min(s, e), max(s, e)
			// Measured in runes before it is copied, as a selection can be
			// the whole of a large file.
			if e-s < maxFindQuery {
				if text := snap.Slice(s, min(e, snap.Len())); len(text) < maxFindQuery {
					f.query = text
				}
			}
		}
	}
	f.open = true
	f.replacing = replace || f.replacing && f.open
	f.stale = true
	f.focusQuery()
}

func (f *findState) focusQuery() {
	if f.field == nil || !f.field.Valid() {
		f.focusNext = true
		return
	}
	f.queryValue.Set(f.query)
	f.field.SetTextSelection(0, utf8.RuneCountInString(f.query))
	f.field.Focus(ui.FocusOptions{PreventScroll: true})
}

// maxFindQuery is the longest selection find takes as its query, in bytes.
const maxFindQuery = 2000

// findStep goes to the next match of find, or the previous, opening find:
// in a terminal with the keyboard its output's, in a Markdown preview its
// rendered text's, else the editor's.
func (a *app) findStep(by int) {
	if s := a.findTerminal(); s != nil {
		a.termFindStep(s, by)
		return
	}
	if v := a.activeViewer(); v != nil {
		switch {
		case v.pdf != nil:
			if len(v.pdf.results.pages) > 0 {
				v.pdf.stepMatch(by)
			} else {
				v.pdf.focusFind()
			}
			return
		case v.hex != nil:
			if by > 0 && v.hex.query != "" {
				a.searchHex(v.hex)
			} else {
				v.hex.focusFind()
			}
			return
		}
	}
	a.find.open = true
	if v := a.activeDiff(); v != nil {
		a.stepDiff(v, by)
		return
	}
	if v := a.activeMarkdown(); v != nil {
		a.findPreview = v.markdown
		a.stepPreview(v.markdown, by)
		return
	}
	if d := a.textEditor(); d != nil {
		a.step(d, by)
	}
}

func (a *app) closeFind() {
	a.find.open = false
	a.find.cancelPagedScan()
	a.focusColumn()
}

// asyncSearchBytes is the size of a document past which find looks for
// its matches in the background as it is edited, keeping typing quick.
const asyncSearchBytes = 256 << 10

// compile makes the regular expression of the query and its options.
func (f *findState) compile() (*regexp.Regexp, error) {
	return compileQuery(f.query, f.matchCase, f.word, f.regex)
}

// compileQuery makes the regular expression of a query of find or
// search and its options.
func compileQuery(query string, matchCase, word, regex bool) (*regexp.Regexp, error) {
	expr := query
	if !regex {
		expr = regexp.QuoteMeta(expr)
	}
	if word {
		expr = `\b` + expr + `\b`
	}
	if !matchCase {
		expr = "(?i)" + expr
	}
	return regexp.Compile("(?m)" + expr)
}

// scanMatches returns the rune offsets of re's matches in a snapshot. It
// may run on any goroutine.
func scanMatches(re *regexp.Regexp, snap ui.TextSnapshot) [][2]int {
	text := snap.String()
	var matches [][2]int
	runes, at := 0, 0 // the rune offset of byte at
	for _, m := range re.FindAllStringIndex(text, maxMatches) {
		if m[0] == m[1] {
			continue // empty matches, as of ^ or a*
		}
		runes += utf8.RuneCountInString(text[at:m[0]])
		start := runes
		runes += utf8.RuneCountInString(text[m[0]:m[1]])
		at = m[1]
		matches = append(matches, [2]int{start, runes})
	}
	return matches
}

// search finds the matches of the query in d, unless they were found for
// its text as it is.
func (a *app) search(d *editor) {
	a.searchIn(d, false)
}

// searchIn is search, which in the background, when async is set and d
// is large, only changes the matches when they are found: until then the
// matches of the text before the edit show.
func (a *app) searchIn(d *editor, async bool) {
	f := &a.find
	if d.paged != nil {
		a.searchPaged(d)
		return
	}
	if f.paged {
		f.cancelPagedScan()
		f.paged, f.stale = false, true
	}
	snap := d.buf.Snapshot()
	key := f.pattern()
	if !f.stale && f.key == key && f.doc == d.id && f.version == snap.Version() {
		return
	}
	queryChanged := f.key != key || f.doc != d.id
	// Another document shown, as in the column the keyboard moves to,
	// shows its matches and keeps its selection.
	sameQuery := f.key == key
	if async && !queryChanged && f.re != nil && snap.ByteLen() > asyncSearchBytes {
		if f.pending == snap.Version() && f.pendingDoc == d.id {
			return // on its way
		}
		f.pending, f.pendingDoc = snap.Version(), d.id
		re, id := f.re, d.id
		bg.Go(func() {
			defer recoverCrash()
			matches := scanMatches(re, snap)
			a.post(func() {
				if f.pending != snap.Version() || f.pendingDoc != id {
					return // superseded
				}
				f.pending, f.pendingDoc = 0, 0
				if f.key != key || f.doc != id || d.buf.Version() != snap.Version() {
					return // the query or the text changed meanwhile
				}
				a.applyMatches(d, matches, snap.Version(), false)
			})
		})
		return
	}
	f.key, f.doc, f.stale = key, d.id, false
	f.pending, f.pendingDoc = 0, 0
	f.matches, f.err, f.re = f.matches[:0], "", nil
	if f.query == "" {
		f.version, f.cur = snap.Version(), -1
		return
	}
	re, err := f.compile()
	if err != nil {
		f.version, f.err, f.cur = snap.Version(), locales.FindInvalid(), -1
		return
	}
	f.re = re
	a.applyMatches(d, scanMatches(re, snap), snap.Version(), queryChanged)
	if sameQuery {
		f.reveal = false
	}
}

// applyMatches takes the matches found in a version of d's text, keeping
// the current match in place, or choosing the first from the caret when
// the query changed.
func (a *app) applyMatches(d *editor, matches [][2]int, version uint64, queryChanged bool) {
	f := &a.find
	f.matches, f.version = matches, version
	if queryChanged || f.cur >= len(f.matches) {
		// The first match from the caret.
		caret := min(d.sel[0], d.sel[1])
		f.cur = sort.Search(len(f.matches), func(i int) bool { return f.matches[i][1] > caret })
		if f.cur == len(f.matches) {
			f.cur = 0
		}
		if len(f.matches) == 0 {
			f.cur = -1
		}
		f.reveal = queryChanged && f.cur >= 0
	}
}

// step moves to the next match, or the previous, round the ends.
func (a *app) step(d *editor, by int) {
	f := &a.find
	a.search(d)
	if len(f.matches) == 0 {
		return
	}
	if f.cur < 0 {
		f.cur = 0
	} else {
		f.cur = (f.cur + by + len(f.matches)) % len(f.matches)
	}
	f.reveal = true
}

// replaceOne replaces the current match, and goes to the next, or with by
// negative to the one before it.
func (a *app) replaceOne(d *editor, by int) {
	if d.paged != nil {
		a.replacePaged(d, by, false)
		return
	}
	f := &a.find
	a.search(d)
	if f.cur < 0 || f.cur >= len(f.matches) || f.re == nil {
		return
	}
	m := f.matches[f.cur]
	old := d.buf.Slice(m[0], m[1])
	with := f.re.ReplaceAllString(old, a.replacement())
	end := m[0] + utf8.RuneCountInString(with)
	d.edit([2]int{end, end}, textEdit{m[0], m[1], with})
	a.search(d)
	if f.cur >= 0 {
		if by < 0 {
			// The previous match is the last before the text put in.
			f.cur = sort.Search(len(f.matches), func(i int) bool { return f.matches[i][0] >= m[0] }) - 1
			if f.cur < 0 {
				f.cur = len(f.matches) - 1
			}
		} else {
			// The next match is the one after the text put in.
			f.cur = sort.Search(len(f.matches), func(i int) bool { return f.matches[i][0] >= end })
			if f.cur == len(f.matches) {
				f.cur = min(0, len(f.matches)-1)
			}
		}
		f.reveal = f.cur >= 0
	}
}

// replaceAll replaces every match.
func (a *app) replaceAll(d *editor) {
	if d.paged != nil {
		a.replacePaged(d, 1, true)
		return
	}
	f := &a.find
	a.search(d)
	if len(f.matches) == 0 || f.re == nil {
		return
	}
	n := len(f.matches)
	with := a.replacement()
	// One step of undo: an edit per match, or of the whole text when
	// there are many.
	if n <= 500 {
		snap := d.buf.Snapshot()
		edits := make([]textEdit, n)
		for i, m := range f.matches {
			edits[i] = textEdit{m[0], m[1], f.re.ReplaceAllString(snap.Slice(m[0], m[1]), with)}
		}
		d.edit(d.sel, edits...)
	} else {
		text := d.buf.String()
		d.edit(d.sel, textEdit{0, d.buf.Len(), f.re.ReplaceAllString(text, with)})
	}
	a.search(d)
	a.fail("%s", locales.FindReplaced(n))
}

// replacement is the text a match is replaced with: as typed, or with
// $1 and the like expanded for a regular expression.
func (a *app) replacement() string { return replaceTemplate(a.find.with, a.find.regex) }

// replaceTemplate is the template a match is replaced by, for
// regexp.Expand and ReplaceAllString: with as typed, or with its $1 and
// the like when it replaces matches of a regular expression, and its
// \n, \t, \r and \\ as a newline, tab, return and backslash.
func replaceTemplate(with string, regex bool) string {
	if regex {
		return regexEscapes.Replace(with)
	}
	return strings.ReplaceAll(with, "$", "$$")
}

// regexEscapes turns the escapes of a regular expression's replacement
// into what they stand for, leaving any other backslash as typed.
var regexEscapes = strings.NewReplacer(`\\`, `\`, `\n`, "\n", `\t`, "\t", `\r`, "\r")

// matchRect is a match in view, in the content of the editor: its line,
// and where it starts and ends along it.
type matchRect struct {
	line   int
	x0, x1 float32
	cur    bool
}

// visibleMatches returns the matches on lines first up to last.
func (a *app) visibleMatches(d *editor, first, last int) []matchRect {
	f := &a.find
	if !f.open || f.paged || f.doc != d.id || len(f.matches) == 0 {
		return nil
	}
	snap := d.buf.Snapshot()
	from, _ := snap.LineRange(first)
	_, to := snap.LineRange(last)
	i := sort.Search(len(f.matches), func(i int) bool { return f.matches[i][1] > from })
	font := a.editorFont(d)
	var out []matchRect
	for ; i < len(f.matches) && f.matches[i][0] <= to && len(out) < 500; i++ {
		m := f.matches[i]
		if m[1] > snap.Len() {
			break // found in a longer text, before an edit
		}
		// A match of several lines is a rect on each of the lines in view.
		start := snap.LineAt(m[0])
		for line := max(start, first); line <= last && len(out) < 500; line++ {
			s, e := snap.LineRange(line)
			if line > start && m[1] <= s {
				break // it ends with the line break before
			}
			x0 := font.width(snap.Slice(s, max(m[0], s)))
			x1 := font.width(snap.Slice(s, min(m[1], e)))
			out = append(out, matchRect{line: line, x0: x0, x1: max(x1, x0+2), cur: i == f.cur})
			if m[1] <= e {
				break
			}
		}
	}
	return out
}

// textWidth measures a run of a line as the editor lays it out.
func (a *app) textWidth(s string) float32 { return a.font.width(s) }

// findCountMin is the narrowest find's count of matches is.
const findCountMin = 74

// findCountWidth is the width of find's count of matches: that of the
// widest text it shows in the app's language, so that none is cut short
// and the buttons after it stay put as the count grows.
func (a *app) findCountWidth() float32 {
	c := ui.Current()
	f := &a.find
	if loc := i18n.Locale(); loc != f.countFor || f.countW == 0 {
		m := locales.In(loc)
		w := float32(findCountMin)
		for _, s := range []string{m.FindCountMore(maxMatches, maxMatches), m.FindInvalid(), m.FindNoResults()} {
			tw, _ := measureEditorText(c.Theme(), 0, ui.Span{Text: s, Style: style.Of(style.FontSize(findCountSize), style.FontFeatures("tnum"))})
			w = max(w, tw+4)
		}
		f.countW, f.countFor = w, loc
	}
	return f.countW
}

// findCountSize is the font size of find's count of matches.
const findCountSize = 11.5

// findView is the find widget, over the top right of the editor.
func (a *app) findView(d *editor) {
	ui.Show(func() bool { a.uiChanges(); return a.find.open }, func() {
		a.findBoxView(findBox{
			refresh: func() {
				if a.findReveal(d) {
					a.invalidate()
				}
			},
			status: func() findStatus {
				f := &a.find
				return findStatus{len(f.matches), f.cur, f.err}
			},
			step:       func(by int) { a.step(d, by) },
			replaceOne: func(by int) { a.replaceOne(d, by) },
			replaceAll: func() { a.replaceAll(d) },
		})
	})
}

// findReveal finds the matches of find in d, as it is open, and has d
// select the match find goes to, reporting whether it asked it to. Built
// before d, the pass a find arrow is clicked in ends having d go there.
func (a *app) findReveal(d *editor) bool {
	f := &a.find
	if !f.open {
		return false
	}
	if d.paged != nil {
		if err := d.flushPagedEdit(); err != nil {
			a.fail("%s", err.Error())
			return false
		}
	}
	a.searchIn(d, true)
	if !f.reveal || f.cur < 0 || f.cur >= len(f.matches) {
		return false
	}
	m := f.matches[f.cur]
	f.reveal = false
	if f.paged {
		if err := d.selectNormalizedMatch(m[0], m[1]); err != nil {
			a.fail("%s", err.Error())
			return false
		}
	} else {
		d.selectRange(m[0], m[1], true)
	}
	return true
}

type findStatus struct {
	n, cur int
	err    string
}

type findBox struct {
	status     func() findStatus
	refresh    func()
	step       func(int)
	replaceOne func(int)
	replaceAll func()
}

// findBoxView mounts one set of fields while Find is open. Result and
// option updates keep their focus, selection and input-method state.
func (a *app) findBoxView(b findBox) {
	c := ui.Current()
	f := &a.find
	canReplace := b.replaceOne != nil
	countW, padY := a.findCountWidth(), a.findFieldPad()
	query, replacement := ui.NewSignal(f.query), ui.NewSignal(f.with)
	status := ui.NewSignal(findStatus{})
	ui.Watch(a.uiChanges, func(_, _ uint64) {
		if f.query != query.Peek() {
			query.Set(f.query)
		}
		if f.with != replacement.Peek() {
			replacement.Set(f.with)
		}
		if b.refresh != nil {
			b.refresh()
		}
		status.Set(b.status())
	})
	ui.Watch(query.Get, func(value, _ string) {
		if value != f.query {
			f.query = value
			f.stale = true
			a.invalidate()
		}
	})
	ui.Watch(replacement.Get, func(value, _ string) { f.with = value })
	box := a.floating(ui.Column().Key("find-box").Style(style.Position(style.Absolute), style.Top(4), style.Right(22),
		style.Width(430), style.Padding(5, 6), style.Gap(4), style.Radius(8)), false).
		Ref(&f.box).Role(ui.RoleToolbar).Label(locales.FindLabel()).
		OnShortcut(0, ui.KeyEscape, a.closeFind)
	firstLine := func(gap float32, children func()) {
		ui.Row().Style(style.Height(findFieldH), style.Gap(gap), style.Align(style.Center)).Children(children)
	}
	makeField := func(label string, value *ui.Signal[string], enter func(int)) *ui.TextAreaElement {
		in := ui.TextAreaBase(value).Lines(1, 6).Placeholder(label).
			ReadOnly(func() bool { a.uiChanges(); return a.chording() }).
			OnTextKey(func(key ui.TextKey) bool {
				if key.Key != ui.KeyEnter {
					return false
				}
				enter(enterStepMods(key.Mods))
				return true
			})
		a.textKeys(in.Element)
		in.Style(style.Grow(1), style.FontSize(findFieldSize), style.Padding(padY, 0)).Label(label)
		return in
	}
	fieldStyle := func() style.Attr {
		return style.Of(style.Grow(1), style.MinHeight(findFieldH), style.Padding(0, 8),
			style.Align(style.Start), style.Radius(5), style.Background(a.pal.editor),
			style.BorderWidth(1), style.BorderColor(a.pal.border), style.FocusWithin(style.BorderColor(a.pal.accentDim)), fieldFocus)
	}
	noResults := func() bool { return status.Get().n == 0 }
	box.Children(func() {
		ui.Row().Style(style.Gap(4), style.Align(style.Start)).Children(func() {
			if canReplace {
				firstLine(0, func() {
					toggle := ui.ButtonBase().Key("find-toggle-replace").Style(style.Width(18), style.Height(22),
						style.Radius(4), style.Justify(style.Center), style.Align(style.Center),
						style.Hover(style.Background(a.pal.hover)), hoverFade).
						Label(locales.FindToggleReplace()).OnClick(func() { f.replacing = !f.replacing; a.changed() })
					toggle.Children(func() {
						ui.DynamicOn(func() bool { a.uiChanges(); return f.replacing }, func(on bool) {
							chevron(on).Style(style.FontSize(13), style.TextColor(a.pal.muted))
						})
					})
				})
			}
			ui.Row().Style(fieldStyle(), style.Gap(2)).Children(func() {
				in := makeField(locales.FindLabel(), query, func(step int) {
					if status.Peek().n == 0 && f.query != "" {
						f.shook = c.Now()
						shake(box, f.shook)
					}
					b.step(step)
					a.invalidate()
				})
				in.Key("find-query").Ref(&f.input)
				f.field, f.queryValue = in, query
				if f.focusNext {
					in.AutoFocus(ui.FocusOptions{PreventScroll: true})
					in.SetTextSelection(0, utf8.RuneCountInString(f.query))
					f.focusNext = false
				}
				ui.OnCleanup(func() {
					if f.field == in {
						f.field, f.queryValue = nil, nil
					}
				})
				ui.Row().Style(style.Height(findFieldH-2), style.Gap(2), style.Align(style.Center)).Children(func() {
					stale := func() { f.stale = true }
					a.optionToggle(iconCase(), locales.FindMatchCase(), &f.matchCase, stale)
					a.optionToggle(iconWord(), locales.FindWholeWord(), &f.word, stale)
					a.optionToggle(iconRegex(), locales.FindRegex(), &f.regex, stale)
				})
			})
			firstLine(4, func() {
				ui.Text(func() string {
					s := status.Get()
					switch {
					case s.err != "":
						return s.err
					case query.Get() == "":
						return ""
					case s.n >= maxMatches:
						return locales.FindCountMore(s.cur+1, maxMatches)
					case s.n > 0:
						return locales.FindCount(s.cur+1, s.n)
					default:
						return locales.FindNoResults()
					}
				}).Style(style.FontSize(findCountSize), style.FontFeatures("tnum"), style.TextColor(func() style.Color {
					s := status.Get()
					if s.err != "" || s.n == 0 && query.Get() != "" {
						return a.pal.dangerFg
					}
					return a.pal.muted
				}), style.Width(countW), style.SingleLine(true), style.TextAlign(style.Center))
				a.iconButton(iconArrowUp(), locales.FindPrevMatch(keyText("Shift+Enter")), false).Disabled(noResults).OnClick(func() { b.step(-1); a.invalidate() })
				a.iconButton(iconArrowDown(), locales.FindNextMatch(), false).Disabled(noResults).OnClick(func() { b.step(1); a.invalidate() })
				a.iconButton(iconX(), locales.CloseEsc(), false).OnClick(func() { a.closeFind(); a.invalidate() })
			})
		})
		ui.Show(func() bool { a.uiChanges(); return canReplace && f.replacing }, func() {
			ui.Row().Style(style.Gap(4), style.Align(style.Start), style.Padding(0, 0, 0, 22)).Children(func() {
				ui.Row().Style(fieldStyle()).Children(func() {
					makeField(locales.FindReplace(), replacement, func(by int) { b.replaceOne(by); a.invalidate() }).Key("find-with")
				})
				firstLine(4, func() {
					a.iconButton(iconReplace(), locales.FindReplaceOne(), false).Disabled(noResults).OnClick(func() { b.replaceOne(1); a.invalidate() })
					a.iconButton(iconReplaceAll(), locales.FindReplaceAll(), false).Disabled(noResults).OnClick(func() { b.replaceAll(); a.invalidate() })
					ui.Box().Style(style.Width(countW + 30))
				})
			})
		})
	})
}

// findFieldH is the height of a field of find on one line, and of each
// row of the widget.
const findFieldH = 26

// findFieldSize is the font size of the fields of find.
const findFieldSize = 12.5

// findFieldPad is the room above and below the text of a field of find
// that sets its one line in the middle of findFieldH.
func (a *app) findFieldPad() float32 {
	c := ui.Current()
	f := &a.find
	if f.lineH == 0 {
		_, f.lineH = measureEditorText(c.Theme(), 0, ui.Span{Text: "Xg", Style: style.FontSize(findFieldSize)})
	}
	return max(0, (findFieldH-2-f.lineH)/2)
}

// enterStepMods is the direction Find moves when Enter is pressed.
func enterStepMods(mods ui.Modifiers) int {
	if mods&ui.Shift != 0 {
		return -1
	}
	return 1
}

// optionToggle is a retained Find or Search option button.
func (a *app) optionToggle(icon *ui.SVG, label string, on *bool, changed ...func()) ui.Element {
	b := ui.ButtonBase().Key(label).Style(style.Width(22), style.Height(20), style.Radius(4),
		style.Justify(style.Center), style.Align(style.Center), hoverFade,
		style.Dynamic(func() style.Attr {
			a.uiChanges()
			if *on {
				return style.Of(style.Background(a.pal.active), style.BorderWidth(1), style.BorderColor(a.pal.accentDim))
			}
			return style.Hover(style.Background(a.pal.hover))
		})).Label(label).Tooltip(label)
	pressPose(b)
	b.Children(func() {
		ui.Icon(icon).Style(style.FontSize(13), style.TextColor(func() style.Color {
			a.uiChanges()
			if *on {
				return a.pal.text
			}
			return a.pal.muted
		}))
	})
	return b.OnClick(func() {
		*on = !*on
		for _, notify := range changed {
			notify()
		}
		a.changed()
	})
}
