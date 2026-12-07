package main

import (
	"fmt"
	"math"
	"regexp"
	"slices"
	"sort"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"github.com/yuin/goldmark/ast"
	"github.com/yuin/goldmark/parser"
	"github.com/yuin/goldmark/text"

	"lidelle/internal/bg"
	"lidelle/internal/symbols"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// headingOutline is the outline of a Markdown document's headings, as the
// breadcrumbs show it, kept for the version of the text it was read from.
type headingOutline struct {
	version uint64
	// read is set once the headings were read, and reading while they are
	// read again in the background, for a later version.
	read, reading bool
	heads         []symbols.Symbol
	// labels are the headings' text as a reader sees it, without its
	// marks: a link's label, not its address, by the place of each.
	labels []string
	// parent is the heading each is under, -1 for one at the top, and
	// kids the headings right under each, roots those at the top.
	parent []int
	kids   map[int][]int
	roots  []int
}

// headingsOf returns the outline of the headings of a Markdown document.
// The first is read at once; after an edit, the last one read stands
// while the text is read again in the background, as reading a long note
// at each key would slow typing.
func (a *app) headingsOf(d *document) *headingOutline {
	o := &d.headings
	version := d.buf.Version()
	switch {
	case !o.read:
		*o = readOutline(d.buf.Snapshot())
		o.version, o.read = version, true
	case o.version != version && !o.reading:
		o.reading = true
		snap := d.buf.Snapshot()
		bg.Go(func() {
			defer recoverCrash()
			n := readOutline(snap)
			n.version, n.read = version, true
			a.post(func() {
				*o = n
				a.invalidate()
			})
		})
	}
	return o
}

// readOutline reads the outline of the headings of a Markdown text, with
// the text each shows.
func readOutline(snap ui.TextSnapshot) headingOutline {
	o := outlineOf(symbols.Find(snap, true))
	o.labels = headingLabels(snap, o.heads)
	return o
}

// headingMarks are the characters a heading's Markdown is marked with;
// a heading without any shows as it is written.
const headingMarks = "\\`*_[]<>!&~="

// linkDefinition finds the label of a link reference definition, not a
// footnote's.
var linkDefinition = regexp.MustCompile(`^ {0,3}\[([^\]^][^\]]*)\]:`)

// headingLabels are the texts headings show: their Markdown read as a
// reader sees it, with links by reference resolved against the text's
// definitions. One left with nothing to show shows as it is written.
func headingLabels(snap ui.TextSnapshot, heads []symbols.Symbol) []string {
	labels := make([]string, len(heads))
	var md parser.Parser
	var refs []parser.Reference
	read := false
	for i, h := range heads {
		labels[i] = h.Name
		if !strings.ContainsAny(h.Name, headingMarks) {
			continue
		}
		if md == nil {
			md = markdownParser(false)
		}
		// The definitions read once, for the first heading that may link.
		if !read && strings.Contains(h.Name, "[") {
			refs, read = linkDefinitions(snap), true
		}
		if s := headingLabel(md, refs, h.Name); s != "" {
			labels[i] = s
		}
	}
	return labels
}

// linkDefinitions are the link reference definitions of a Markdown text,
// those with lines short enough to be read.
func linkDefinitions(snap ui.TextSnapshot) []parser.Reference {
	var refs []parser.Reference
	for i := range snap.LineCount() {
		s, e := snap.LineRange(i)
		if e-s > 400 {
			continue
		}
		line := snap.Slice(s, e)
		if !strings.Contains(line, "]:") {
			continue
		}
		if m := linkDefinition.FindStringSubmatch(line); m != nil {
			refs = append(refs, parser.NewReference([]byte(m[1]), nil, nil))
		}
	}
	return refs
}

// headingLabel is the text a heading's Markdown shows, read as a heading
// so that one like "1. Steps" is not read as a list.
func headingLabel(md parser.Parser, refs []parser.Reference, name string) string {
	src := []byte("# " + name)
	pc := parser.NewContext()
	for _, r := range refs {
		pc.AddReference(r)
	}
	tree := md.Parse(text.NewReader(src), parser.WithContext(pc))
	h, ok := tree.FirstChild().(*ast.Heading)
	if !ok {
		return ""
	}
	return strings.TrimSpace(headingSpaces.ReplaceAllString(markdownPlainText(h, src), " "))
}

// headingSpaces are the runs of spaces markup left out of a heading's
// text leaves behind.
var headingSpaces = regexp.MustCompile(`[ \t]{2,}`)

// outlineOf nests headings by their levels: each under the last before it
// of a lower level.
func outlineOf(heads []symbols.Symbol) headingOutline {
	o := headingOutline{heads: heads, parent: make([]int, len(heads)), kids: map[int][]int{}}
	var stack []int
	for i, h := range heads {
		for len(stack) > 0 && len(heads[stack[len(stack)-1]].Detail) >= len(h.Detail) {
			stack = stack[:len(stack)-1]
		}
		o.parent[i] = -1
		if len(stack) > 0 {
			o.parent[i] = stack[len(stack)-1]
			o.kids[o.parent[i]] = append(o.kids[o.parent[i]], i)
		} else {
			o.roots = append(o.roots, i)
		}
		stack = append(stack, i)
	}
	return o
}

// label is the text heading i shows, its source for an outline read
// without them.
func (o *headingOutline) label(i int) string {
	if i < len(o.labels) {
		return o.labels[i]
	}
	return o.heads[i].Name
}

// chain is the headings that hold a line, from the outermost: the last
// heading at or before it, and those it is under. Empty before the first.
func (o *headingOutline) chain(line int) []int {
	var out []int
	for i := o.headingAt(line); i >= 0; i = o.parent[i] {
		out = append(out, i)
	}
	for l, r := 0, len(out)-1; l < r; l, r = l+1, r-1 {
		out[l], out[r] = out[r], out[l]
	}
	return out
}

// headingAt is the last heading at or before a line, -1 for none.
func (o *headingOutline) headingAt(line int) int {
	return sort.Search(len(o.heads), func(i int) bool { return o.heads[i].Line > line }) - 1
}

// placeLine is the line of a place at the top of a preview, the last
// line for its end. A line more than half in view counts, as a heading
// scrolled to sits a hair below the top.
func placeLine(place float32) int {
	if place == markdownEnd {
		return math.MaxInt
	}
	return int(place + 0.5)
}

// headingLevel names a heading's level, as H2, by its marks.
func headingLevel(h symbols.Symbol) string { return fmt.Sprintf("H%d", len(h.Detail)) }

// readingLine is the line of a document's text the reader is at: the
// caret's, or in the Reading view, which has none, the line at the top of
// what shows.
func readingLine(d *editor) int {
	if d.preview != nil {
		if m := d.preview.markdown; m != nil {
			return placeLine(m.sync.top)
		}
		return -1
	}
	snap := d.buf.Snapshot()
	return snap.LineAt(min(d.sel[1], snap.Len()))
}

// headingCrumbs are the headings of a Markdown document the reader is
// in, after the file's name, and nil for another document, one without
// headings, or a place before the first.
func (a *app) headingCrumbs(d *editor) (*headingOutline, []int) {
	if d == nil || !isMarkdown(d.document) || d.preview != nil && d.preview.markdown == nil {
		return nil, nil
	}
	o := a.headingsOf(d.document)
	if len(o.heads) == 0 {
		return nil, nil
	}
	return o, o.chain(readingLine(d))
}

// openHeadingCrumbs opens the box of the headings of the document tab t
// of column col shows, below heading crumb at, or closes it if it is the
// one open.
func (a *app) openHeadingCrumbs(col *column, t *colTab, at int) {
	k := &a.crumbs
	if k.open && k.tab == t && k.heads && k.at == at {
		k.open = false
		return
	}
	*k = crumbsPicker{
		open: true, col: col, tab: t, file: t.path(), heads: true, at: at, gen: k.gen + 1,
		outline: ui.NewSet[int](), sel: -1, focus: true, reveal: "-",
	}
	// Every heading open, as VS Code's outline opens.
	o := a.headingsOf(t.ed.document)
	for i := range o.kids {
		k.outline.Add(i)
	}
}

// headingFilter is what a query of the box of headings found: the
// headings it matched, with the places of the characters it matched, and
// the headings that show, those matched and those they are under, as the
// tree's roots and kids. Nil hits shows them all.
type headingFilter struct {
	query   string
	version uint64
	hits    map[int][]int
	roots   []int
	kids    map[int][]int
}

// filterHeadings finds the headings the box's query matches, once for
// each query and version of the outline.
func (k *crumbsPicker) filterHeadings(o *headingOutline) *headingFilter {
	q := strings.TrimSpace(k.query)
	f := &k.filter
	if f.query == q && f.version == o.version && (q == "") == (f.hits == nil) {
		return f
	}
	*f = headingFilter{query: q, version: o.version}
	if q == "" {
		return f
	}
	names := make([]string, len(o.heads))
	for i := range o.heads {
		names[i] = o.label(i)
	}
	f.hits = map[int][]int{}
	f.kids = map[int][]int{}
	shown := map[int]bool{}
	for _, m := range workspace.Fuzzy(names, q, len(names)) {
		f.hits[m.Index] = m.Positions
		for i := m.Index; i >= 0 && !shown[i]; i = o.parent[i] {
			shown[i] = true
		}
	}
	// In the outline's order, each under the heading it is under.
	for i := range o.heads {
		switch {
		case !shown[i]:
		case o.parent[i] < 0:
			f.roots = append(f.roots, i)
		default:
			f.kids[o.parent[i]] = append(f.kids[o.parent[i]], i)
		}
	}
	return f
}

// headingsTree keeps the filter and keyed rows mounted while typing.
func (a *app) headingsTree(d *editor) {
	k := &a.crumbs
	o := a.headingsOf(d.document)
	if len(o.heads) == 0 {
		crumbNote(locales.CrumbsNoHeadings())
		return
	}
	// The file's caret determines the initial tree selection, even when
	// the breadcrumb shows where its Reading view is scrolled.
	snap := d.buf.Snapshot()
	here := o.headingAt(snap.LineAt(min(d.sel[1], snap.Len())))
	query := ui.NewSignal(k.query)
	selected := ui.NewSignal(here)
	k.selectedHeading = selected
	filter := ui.NewMemoFunc(func() headingFilter {
		k.query = query.Get()
		return *k.filterHeadings(o)
	}, nil)
	roots := func() []int {
		f := filter.Get()
		if f.hits != nil {
			return f.roots
		}
		return o.roots
	}
	children := func(i int) []int {
		f := filter.Get()
		if f.hits != nil {
			return f.kids[i]
		}
		return o.kids[i]
	}
	rows := ui.NewMemoFunc(func() []int { return visibleCrumbs(nil, roots(), k.outline, children) }, slices.Equal[[]int])
	choose := func(i int) {
		if i >= 0 && i < len(o.heads) {
			a.closeCrumbs()
			a.goToHeading(d, o.heads[i].Line)
			a.changed()
		}
	}
	var scroll func(int)
	ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Height(explorerRowH+4), style.Padding(0, 8),
		style.Margin(0, 0, 4, 0), style.BorderColor(style.Palette.Border), style.BorderWidth(0, 0, 1, 0)).
		Children(func() {
			ui.Icon(iconSearch()).Style(style.FontSize(12), style.TextColor(style.Palette.TextMuted), style.NoShrink(true))
			in := ui.TextInputBase(query).Placeholder(locales.CrumbsFilterHeadings()).OnSubmit(func() { choose(selected.Peek()) })
			in.Element.Key("crumbs-filter").Style(style.Grow(1), style.FontSize(12.5)).AutoFocus().
				Label(locales.CrumbsFilterHeadings()).OnKey(func(ev ui.KeyEvent) bool {
				r := rows.Peek()
				i := slices.Index(r, selected.Peek())
				switch ev.Key {
				case ui.KeyDown:
					i++
				case ui.KeyUp:
					i--
				case ui.KeyPageDown:
					i += crumbsPage
				case ui.KeyPageUp:
					i -= crumbsPage
				default:
					return false
				}
				if len(r) > 0 {
					i = min(max(i, 0), len(r)-1)
					selected.Set(r[i])
					if scroll != nil {
						scroll(i)
					}
				}
				return true
			})
		})
	ui.Show(func() bool { return len(roots()) == 0 }, func() { crumbNote(locales.CrumbsNoHeadingMatch()) })
	out := ui.Tree(roots, func(i int) int { return i }, children, func(i int, _ ui.TreeRow) {
		h, name := o.heads[i], o.label(i)
		ui.Row().Style(style.Grow(1), style.Gap(6), style.Align(style.Center), style.Height(explorerRowH)).
			Label(name).OnClick(func() { choose(i) }).Children(func() {
			ui.Text(headingLevel(h)).Style(style.FontSize(10.5), style.FontFeatures("tnum"), style.TextColor(style.Palette.TextMuted),
				style.SingleLine(true), style.Width(18), style.NoShrink(true))
			label := ui.Spans(func() []ui.Span {
				f := filter.Get()
				p := a.pal
				if f.hits == nil {
					return []ui.Span{{Text: name, Style: style.TextColor(p.text)}}
				}
				if pos, hit := f.hits[i]; hit {
					return a.matchSpans(name, 0, pos, p.text)
				}
				return []ui.Span{{Text: name, Style: style.TextColor(p.muted)}}
			}).Style(style.FontSize(13), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
			if i == here {
				label.Style(style.FontWeight(600))
				ui.Spacer()
				ui.Box().Key("here").Style(style.Width(6), style.Height(6), style.Radius(3), style.NoShrink(true),
					style.Background(style.Palette.Accent), style.Margin(0, 6, 0, 0))
			}
		})
	}).Expanded(k.outline).Select(selected).RowHeight(crumbsRowH).Indent(treeStep).
		OnActivate(choose).RowLabel(o.label).
		Style(style.Height(func() style.Length { return style.Length(crumbsTreeH(len(rows.Get()))) }))
	out.Element.Key("crumbs-headings").Ref(&k.view)
	scroll = func(i int) { out.ScrollTo(i, 0) }
	ui.WatchFunc(rows.Get, func(r, _ []int) { k.headings.visible = r }, slices.Equal[[]int])
	ui.Watch(func() int { return slices.Index(rows.Get(), selected.Get()) }, func(i, _ int) { k.sel = i })
	ui.Watch(query.Get, func(q, previous string) {
		if q != previous {
			for i := range o.kids {
				k.outline.Add(i)
			}
		}
		f := filter.Peek()
		for i, heading := range rows.Peek() {
			if f.hits == nil && heading == here || f.hits != nil && f.hits[heading] != nil {
				selected.Set(heading)
				scroll(i)
				return
			}
		}
		selected.Set(-1)
	})
}

// crumbsPage is how many rows Page Up and Page Down move in the box.
const crumbsPage = 10

// goToHeading takes an editor to the heading on a line: in its text, the
// caret to the heading at the top, under the lines that stick; in the
// Reading view, the heading scrolled to the top.
func (a *app) goToHeading(d *editor, line int) {
	if d.preview != nil {
		if m := d.preview.markdown; m != nil {
			m.sync.want, m.sync.placing, m.sync.tries = float32(line), true, 0
			a.invalidate()
		}
		return
	}
	a.queueEdit(d, func(d *editor) { a.jumpToScope(d, line) })
}

// headingCrumbsShown are the places in a chain of headings the
// breadcrumbs show, -1 for an ellipsis in the place of those left out: all
// of a short chain, and of a long one the outermost and the innermost two,
// so that where the reader is keeps room to read.
func headingCrumbsShown(n int) []int {
	if n <= 3 {
		out := make([]int, n)
		for i := range out {
			out[i] = i
		}
		return out
	}
	return []int{0, -1, n - 2, n - 1}
}

// headingCrumbsView shows the headings the reader is in, after the file's
// name, each opening the box of the document's headings, the innermost
// brighter. A heading the reader comes into opens its room as it fades in,
// one left closes it, and those after slide along.
func (a *app) headingCrumbsView(col *column, t *colTab, o *headingOutline, chain []int) {
	p := a.pal
	k := &a.crumbs
	for _, n := range headingCrumbsShown(len(chain)) {
		// The ellipsis stands for the headings left out, and opens the
		// box below the innermost of them.
		key, name, label := "heading-more", "…", locales.CrumbsHeadings()
		at := len(chain) - 3
		if n >= 0 {
			name = o.label(chain[n])
			key, label, at = fmt.Sprintf("heading:%d", chain[n]), locales.CrumbsHeadingTip(name), n
		}
		inner := n == len(chain)-1
		ui.Row().Key(key).Style(style.Gap(4), style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Style(crumbIn).Children(func() {
			ui.Icon(iconChevronRight()).Style(style.FontSize(11), style.TextColor(p.faint), style.NoShrink(true))
			on := k.open && k.tab == t && k.heads && k.at == at
			b := ui.ButtonBase().Key("crumb").Style(style.Height(crumbsH-6), style.Padding(0, 5), style.Radius(4), style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Label(label)
			if n < 0 {
				b.Style(style.NoShrink(true))
			}
			b.Style(style.Hover(style.Background(p.hover)))
			b.Style(hoverFade)
			b.Children(func() {
				fg := p.muted
				if inner || on {
					fg = p.text
				}
				ui.Text(name).Style(style.FontSize(12), style.SingleLine(true), style.Shrink(1), style.MinWidth(0), style.TextColor(fg))
			})
			b.OnClick(func() {
				a.openHeadingCrumbs(col, t, at)
				a.changed()
			})
			a.crumbsBox(b, func(k *crumbsPicker) bool { return k.heads && k.tab == t && k.at == at })
		})
	}
}
