package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/plugin"
	"lidelle/internal/settings"
	"lidelle/locales"
)

// viewNode is a node of the tree a plugin renders a view or a preview
// with, which Lidelle draws in its theme.
type viewNode struct {
	Type        string      `json:"type"`
	Children    []*viewNode `json:"children"`
	Gap         float32     `json:"gap"`
	Padding     float32     `json:"padding"`
	Text        string      `json:"text"`
	Muted       bool        `json:"muted"`
	Bold        bool        `json:"bold"`
	Size        float32     `json:"size"`
	Language    string      `json:"language"`
	SVG         string      `json:"svg"`
	Height      float32     `json:"height"`
	Items       []*viewItem `json:"items"`
	Empty       string      `json:"empty"`
	Value       string      `json:"value"`
	Placeholder string      `json:"placeholder"`
	Options     []string    `json:"options"`
	Label       string      `json:"label"`
	Checked     bool        `json:"checked"`
	Icon        string      `json:"icon"`
	Primary     bool        `json:"primary"`
	OnClick     *handlerRef `json:"onClick"`
	OnChange    *handlerRef `json:"onChange"`
	OnSubmit    *handlerRef `json:"onSubmit"`

	// What drawing it keeps: the picture an svg node parsed to, the text
	// an input holds, and the Markdown a markdown node parsed to.
	svg    *ui.SVG
	svgErr string
	input  *ui.Signal[string]
	blocks []markdownBlock
	parsed bool
	// path is where the node is in its tree, by places, as "/2/0": the
	// rows of a list or a tree with no keys are kept under it, so that
	// two lists of a view keep apart the rows at the same places.
	path string
}

// viewItem is a row of a list or a tree node.
type viewItem struct {
	Key         string       `json:"key"`
	Label       string       `json:"label"`
	Description string       `json:"description"`
	Icon        string       `json:"icon"`
	OnClick     *handlerRef  `json:"onClick"`
	Actions     []viewAction `json:"actions"`
	Children    []*viewItem  `json:"children"`
	Open        bool         `json:"open"`

	// path is where the row is in its list or tree, which its state is
	// kept by: its key, or its place under its list's, found as it first
	// draws.
	path string
}

type viewAction struct {
	Icon    string      `json:"icon"`
	Tooltip string      `json:"tooltip"`
	OnClick *handlerRef `json:"onClick"`
}

// pluginView is a view a plugin rendered as a window draws it: its tree,
// the plugin to call back, and the window's own state of it.
type pluginView struct {
	plugin *plugin.Plugin
	tree   *viewNode
	// open are the tree nodes opened or closed by hand, and sel the row
	// last clicked, by path.
	open map[string]bool
	sel  string
}

// renderedView is the tree a plugin rendered a view with last, which
// every window draws.
type renderedView struct {
	plugin *plugin.Plugin
	tree   *viewNode
}

var viewsMu sync.Mutex

// renderView keeps the tree a plugin rendered a view with.
func (h *pluginHost) renderView(p *plugin.Plugin, id string, raw json.RawMessage) error {
	known := false
	for _, v := range p.Contributes.Views {
		known = known || v.ID == id
	}
	if !known {
		return fmt.Errorf("view %s is not in plugin.json", id)
	}
	var n viewNode
	if err := json.Unmarshal(raw, &n); err != nil {
		return err
	}
	h.mu.Lock()
	h.views[id] = &n
	h.mu.Unlock()
	viewsMu.Lock()
	pluginViews[id] = &renderedView{plugin: p, tree: &n}
	viewsMu.Unlock()
	h.redraw()
	return nil
}

// pluginViews are the views rendered, by id.
var pluginViews = map[string]*renderedView{}

// viewState is this window's state of the plugin view of id, as the tree
// the plugin rendered last.
func (a *app) viewState(id string, rv *renderedView) *pluginView {
	pv := a.viewStates[id]
	if pv == nil {
		if a.viewStates == nil {
			a.viewStates = map[string]*pluginView{}
		}
		pv = &pluginView{open: map[string]bool{}}
		a.viewStates[id] = pv
	}
	if pv.tree != nil && pv.tree != rv.tree {
		keepInputs(pv.tree, rv.tree)
	}
	pv.plugin, pv.tree = rv.plugin, rv.tree
	return pv
}

func keepInputs(old, n *viewNode) {
	if old.Type == n.Type && old.input != nil && n.Type == "input" && old.Value == n.Value {
		n.input = old.input
	}
	for i := range min(len(old.Children), len(n.Children)) {
		keepInputs(old.Children[i], n.Children[i])
	}
}

// pluginSlot is a view or a webview the sidebar can show.
type pluginSlot struct {
	id, title, icon string
	plugin          *plugin.Plugin
	webview         *plugin.WebviewContrib
}

// slotsKey is what the views the sidebar can show follow: the plugins,
// the settings that turn them on and off, and the webviews open.
type slotsKey struct {
	gen      uint64
	prefs    *settings.Prefs
	webviews uint64
}

// pluginSlots are the views of the plugins that are on, and their
// webviews that are open: listed anew as those change, not as each frame
// draws the sidebar. On the main thread.
func pluginSlots() []pluginSlot {
	h := plugins
	if h == nil {
		return nil
	}
	h.mu.Lock()
	gen := h.gen
	h.mu.Unlock()
	webviews.Lock()
	wv := webviews.gen
	webviews.Unlock()
	key := slotsKey{gen, h.prefsSnap.Load(), wv}
	if h.slotsListed && h.slotsKey == key {
		return h.slots
	}
	var out []pluginSlot
	for _, p := range h.enabled() {
		for _, v := range p.Contributes.Views {
			out = append(out, pluginSlot{id: v.ID, title: v.Title, icon: v.Icon, plugin: p})
		}
		for i, w := range p.Contributes.Webviews {
			if h.webviewOpen(w.ID) {
				out = append(out, pluginSlot{id: w.ID, title: w.Title, icon: "external", plugin: p, webview: &p.Contributes.Webviews[i]})
			}
		}
	}
	h.slots, h.slotsKey, h.slotsListed = out, key, true
	return out
}

// pluginSidebarView is the id of the plugin view the sidebar shows, ""
// for one of Lidelle's.
func (a *app) pluginSidebarView() string {
	id, _ := strings.CutPrefix(a.window.SidebarView, "plugin:")
	if id == a.window.SidebarView {
		return ""
	}
	return id
}

// showPluginView shows a plugin's view in the sidebar, starting the
// plugin, which renders it.
func (a *app) showPluginView(id string) {
	var slot *pluginSlot
	for _, s := range pluginSlots() {
		if s.id == id {
			slot = &s
		}
	}
	if slot == nil {
		return
	}
	a.window.SidebarView = "plugin:" + id
	if a.window.SidebarClosed {
		a.toggleSidebar()
	}
	a.settings.Changed()
	if slot.webview == nil {
		p := slot.plugin
		plugins.reg.Activate("onView:" + id)
		bg.Go(func() {
			ctx, cancel := context.WithTimeout(context.Background(), plugin.BusyLimit)
			defer cancel()
			p.Request(ctx, "viewShow", map[string]any{"id": id})
		})
	}
}

// pluginSwitches are the sidebar's buttons of the plugins' views.
func (a *app) pluginSwitches() {
	for _, s := range pluginSlots() {
		id := s.id
		a.sidebarSwitch(namedIcon(s.icon), s.title, func() bool {
			a.uiChanges()
			return a.pluginSidebarView() == id
		}, nil, func() { a.showPluginView(id) })
	}
}

// pluginSidebarTitle is the title of the plugin view shown.
func (a *app) pluginSidebarTitle() string {
	id := a.pluginSidebarView()
	for _, s := range pluginSlots() {
		if s.id == id {
			return s.title
		}
	}
	return ""
}

// pluginSidebar draws the plugin view the sidebar shows.
func (a *app) pluginSidebar() {
	id := a.pluginSidebarView()
	var slot *pluginSlot
	for _, s := range pluginSlots() {
		if s.id == id {
			slot = &s
		}
	}
	p := a.pal
	if slot == nil {
		ui.Text(locales.PluginViewGone()).Style(style.FontSize(12), style.TextColor(p.muted), style.Padding(12, 16))
		return
	}
	if slot.webview != nil {
		a.webviewSlot(slot)
		return
	}
	ui.ScrollView().Key("plugin-view:"+id).Style(style.Grow(1), style.MinHeight(0), style.Padding(4, 8, 8, 8)).Children(func() {
		ui.DynamicOn(func() *renderedView {
			a.uiChanges()
			viewsMu.Lock()
			defer viewsMu.Unlock()
			return pluginViews[id]
		}, func(rv *renderedView) {
			if rv == nil || rv.tree == nil {
				ui.Column().Style(style.Padding(28, 20), style.Gap(10), style.Align(style.Center), revealFade).Children(func() {
					ui.Spinner().Style(style.Width(16), style.Height(16))
					ui.Text(locales.PluginViewLoading()).Style(style.FontSize(12), style.TextColor(style.Palette.TextMuted))
				})
				return
			}
			pv := a.viewState(id, rv)
			fadeIn(ui.Column().Key("body")).Children(func() { a.drawViewNode("root", pv.tree, pv) })
		})
	})
}

// drawViewNode draws a node of a plugin's tree, its element of key among
// its siblings.
func (a *app) drawViewNode(key any, n *viewNode, pv *pluginView) {
	p := a.pal
	call := func(ref *handlerRef, v any) {
		if plugins != nil && pv != nil {
			plugins.callHandler(pv.plugin, ref, v)
		}
	}
	switch n.Type {
	case "stack", "row", "":
		var el ui.Element
		if n.Type == "row" {
			el = ui.Row().Key(key).Style(style.Align(style.Center))
		} else {
			el = ui.Column().Key(key)
		}
		gap := n.Gap
		if gap == 0 {
			gap = 6
		}
		el.Style(style.Gap(gap)).Style(style.Padding(n.Padding, n.Padding)).Children(func() {
			for i, ch := range n.Children {
				if ch.path == "" {
					ch.path = n.path + "/" + strconv.Itoa(i)
				}
				a.drawViewNode(i, ch, pv)
			}
		})
	case "text":
		size := n.Size
		if size == 0 {
			size = 12.5
		}
		col := p.text
		if n.Muted {
			col = p.muted
		}
		t := ui.Text(n.Text).Key(key).Style(style.FontSize(size), style.TextColor(col)).Selectable()
		if n.Bold {
			t.Style(style.FontWeight(650))
		}
	case "markdown":
		a.viewMarkdown(key, n)
	case "code":
		ui.Text(n.Text).Key(key).Style(style.Font(a.settings.FontFamily), style.FontSize(a.settings.FontSize*0.9), style.TextColor(p.text), style.Background(p.surfaceHover), style.Padding(6, 8), style.Radius(5)).Selectable()
	case "svg":
		if n.svg == nil && n.svgErr == "" {
			s, err := ui.ParseSVG([]byte(n.SVG))
			if err != nil {
				n.svgErr = err.Error()
			} else {
				n.svg = s
			}
		}
		if n.svg == nil {
			ui.Text(n.svgErr).Key(key).Style(style.FontSize(12), style.TextColor(p.dangerFg))
			return
		}
		w, h := n.svg.Size()
		height := n.Height
		if height == 0 {
			height = min(h, 400)
		}
		ui.Image(n.svg).Key(key).Style(style.Height(height), style.Width(height*w/max(h, 1)), style.MaxWidth(style.Percent(100)))
	case "list":
		ui.Column().Key(key).Style(style.Gap(1)).Children(func() {
			if len(n.Items) == 0 && n.Empty != "" {
				a.viewEmpty("", n.Empty)
			}
			for i, it := range n.Items {
				a.viewItemRow(n.path, i, it, pv)
			}
		})
	case "tree":
		ui.Column().Key(key).Style(style.Gap(1)).Children(func() {
			for i, it := range n.Items {
				a.viewTreeRow(n.path, i, it, 0, pv)
			}
		})
	case "input":
		if n.input == nil {
			n.input = ui.NewSignal(n.Value)
		}
		in := ui.TextInput(n.input).Placeholder(n.Placeholder).OnSubmit(func() { call(n.OnSubmit, n.input.Peek()) })
		a.textKeys(in.Element).Key(key).Style(style.FontSize(12.5)).Label(n.Placeholder)
		last := n.input.Peek()
		ui.Watch(n.input.Get, func(value, _ string) {
			if value != last {
				last = value
				call(n.OnChange, value)
			}
		})
	case "select":
		label := ui.NewSignal(n.Value)
		if n.Value == "" && len(n.Options) > 0 {
			label = ui.NewSignal(n.Options[0])
		}
		b := ui.ButtonBase().Key(key).Style(style.Padding(4, 8), style.Radius(5), style.Gap(6), style.Align(style.Center), style.Background(p.surfaceHover)).Label(label)
		b.Children(func() {
			ui.Text(label).Style(style.FontSize(12.5), style.TextColor(p.text), style.Grow(1))
			ui.Icon(iconChevronDown()).Style(style.FontSize(12), style.TextColor(p.muted))
		})
		b.Menu(func(m *ui.Menu) {
			for _, o := range n.Options {
				m.Item(o).Checked(o == n.Value).OnClick(func() {
					n.Value = o
					label.Set(o)
					call(n.OnChange, o)
				})
			}
		})
	case "checkbox":
		checked := ui.NewSignal(n.Checked)
		ui.Checkbox(checked, n.Label).Key(key)
		ui.Watch(checked.Get, func(on, _ bool) {
			if on != n.Checked {
				n.Checked = on
				call(n.OnChange, on)
			}
		})
	case "button":
		var b ui.Element
		if n.Primary {
			b = ui.PrimaryButton(n.Label).Key(key)
		} else {
			b = ui.Button(n.Label).Key(key)
		}
		b.Style(style.FontSize(12)).Style(style.Padding(3, 10))
		pressPose(b)
		b.OnClick(func() { call(n.OnClick, nil) })
	case "progress":
		if n.Value == "" {
			ui.Spinner().Key(key).Style(style.Width(12), style.Height(12))
		} else {
			var f float32
			fmt.Sscan(n.Value, &f)
			ui.Box().Key(key).Style(style.Height(4), style.Radius(2), style.Background(p.surfaceHover)).Children(func() {
				ui.Box().Style(style.Height(4), style.Radius(2), style.Width(style.Percent(min(max(f, 0), 1)*100)), style.Background(p.accent))
			})
		}
	case "divider":
		ui.Box().Key(key).Style(style.Height(1), style.Background(p.border), style.Margin(4, 0))
	case "empty":
		ui.Column().Key(key).Children(func() { a.viewEmpty(n.Icon, n.Text) })
	default:
		ui.Text(locales.PluginViewUnknown(n.Type)).Key(key).Style(style.FontSize(12), style.TextColor(p.muted))
	}
}

// viewMarkdown draws Markdown a plugin gave: its headings, paragraphs and
// code, as the preview has them.
func (a *app) viewMarkdown(key any, n *viewNode) {
	if !n.parsed {
		n.parsed = true
		n.blocks = parseMarkdown([]byte(n.Text), "", "", nil)
	}
	a.markdownBlocksView(key, n.blocks, a.settings.FontSize)
}

// markdownBlocksView draws blocks of Markdown at a size, as a view's
// Markdown and a hover's documentation show.
func (a *app) markdownBlocksView(key any, blocks []markdownBlock, size float32) {
	p := a.pal
	ui.Column().Key(key).Style(style.Gap(6)).Children(func() {
		for k, b := range blocks {
			switch b.kind {
			case markdownHeading:
				sz := size * (1.5 - 0.12*float32(min(b.level, 4)))
				var spans []ui.Span
				for _, r := range b.runs {
					sp := a.markdownSpan(r, p.text, sz, false)
					sp.Style = style.Of(sp.Style, style.FontWeight(700))
					spans = append(spans, sp)
				}
				ui.Spans(spans).Key(k).Style(style.FontSize(sz)).Selectable()
			case markdownRule:
				ui.Box().Key(k).Style(style.Height(1), style.Background(p.border), style.Margin(4, 0))
			case markdownCodeBlock:
				var spans []ui.Span
				for _, r := range b.runs {
					spans = append(spans, a.markdownSpan(r, p.text, size*0.9, true))
				}
				ui.Spans(spans).Key(k).Style(style.FontSize(size*0.9), style.Background(p.surfaceHover), style.Padding(6, 8), style.Radius(5)).Selectable()
			default:
				var spans []ui.Span
				for _, r := range b.runs {
					spans = append(spans, a.markdownSpan(r, p.text, size, false))
				}
				switch {
				case len(spans) == 0:
				case b.marker != "":
					// The item's bullet or number before it, in the room
					// its indent leaves.
					ui.Row().Key(k).Style(style.Padding(0, 0, 0, float32(b.indent)*14)).Children(func() {
						ui.Text(b.marker).Style(style.FontSize(size), style.TextColor(p.muted), style.Width(14+0.65*size*float32(len([]rune(b.marker))-1)), style.SingleLine(true))
						ui.Spans(spans).Key("item").Style(style.FontSize(size), style.Grow(1), style.MinWidth(0)).Selectable()
					})
				default:
					ui.Spans(spans).Key(k).Style(style.FontSize(size)).Selectable()
				}
			}
		}
	})
}

// viewRowH is how tall a row of a plugin's list or tree is: as the
// Explorer's, with a pixel more for the description's descenders.
const viewRowH = explorerRowH + 1

// viewRowStep is how far each level of a plugin's tree indents.
const viewRowStep = 12

// treeKids is how the rows of a node of a plugin's tree come and go as it
// opens and closes: they unfold rather than jump.
var treeKids = style.Of(ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Size: true}), style.Enter(style.Height(0), style.Opacity(0)), style.Exit(style.Height(0), style.Opacity(0)))

// rowPath is where a row of a plugin's list or tree is, under the path of
// its parent, worked out once.
func rowPath(it *viewItem, parent string, i int) string {
	if it.path == "" {
		if it.Key != "" {
			it.path = "k:" + it.Key
		} else {
			it.path = parent + "/" + strconv.Itoa(i)
		}
	}
	return it.path
}

// viewRow is a row of a plugin's list or tree, as the Explorer's: in the
// tint of the pointer, or of the choice once clicked.
func (a *app) viewRow(key any, it *viewItem, indent float32, pv *pluginView) ui.Element {
	p := a.pal
	row := ui.ButtonBase().Key(key).Style(style.Height(viewRowH), style.Padding(0, 4, 0, indent), style.Gap(6), style.Radius(5), style.Justify(style.Start), style.Align(style.Center)).Label(it.Label)
	row.Style(style.Hover(style.Background(p.hover)), style.Background(func() style.Color {
		a.uiChanges()
		if pv.sel == it.path {
			return a.pal.active
		}
		return style.Transparent
	}))
	row.Style(hoverFade)
	return row
}

// viewRowContent is what a row of a plugin's shows: its icon, a file's as
// the Explorer has it, its label, and what it says beside it.
func (a *app) viewRowContent(it *viewItem) {
	p := a.pal
	switch name := strings.ToLower(it.Icon); {
	case name == "file":
		icon, col := fileIcon(p, it.Label)
		iconElement(icon, 14, col).Style(style.NoShrink(true))
	case name != "":
		ui.Icon(namedIcon(name)).Style(style.FontSize(14), style.TextColor(p.muted), style.NoShrink(true))
	}
	// The description gives way first, then the label.
	ui.Text(it.Label).Style(style.FontSize(13), style.TextColor(p.text), style.SingleLine(true), style.Shrink(1), style.MinWidth(24))
	if it.Description != "" {
		ui.Text(it.Description).Style(style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1000), style.MinWidth(0))
	}
}

// viewRowActions are a row's buttons, while the pointer is over it.
func (a *app) viewRowActions(it *viewItem, pv *pluginView) {
	p := a.pal
	ui.Spacer()
	for j := range it.Actions {
		ac := &it.Actions[j]
		b := ui.ButtonBase().Key(j).Style(style.Width(20), style.Height(20)).Style(style.Radius(4), style.Justify(style.Center), style.Align(style.Center), style.NoShrink(true)).
			Label(ac.Tooltip).Tooltip(ac.Tooltip).Style(revealFade)
		col := p.muted
		b.Style(style.Hover(style.Background(p.hover)))
		pressPose(b)
		b.Children(func() {
			ui.Icon(namedIcon(ac.Icon)).Style(style.FontSize(13), style.TextColor(col))
		})
		b.OnClick(func() {
			plugins.callHandler(pv.plugin, ac.OnClick, nil)
		})
	}
}

// viewItemRow draws a row of a list.
func (a *app) viewItemRow(parent string, i int, it *viewItem, pv *pluginView) {
	path := rowPath(it, parent, i)
	var key any = i
	if it.Key != "" {
		key = it.Key
	}
	row := a.viewRow(key, it, 8, pv)
	row.OnClick(func() {
		pv.sel = path
		a.changed()
		if it.OnClick != nil {
			plugins.callHandler(pv.plugin, it.OnClick, nil)
		}
	})
	hovered := ui.NewSignal(false)
	row.OnHover(hovered.Set)
	row.Children(func() {
		a.viewRowContent(it)
		ui.Show(hovered, func() { a.viewRowActions(it, pv) })
	})
}

// viewTreeRow draws a node of a tree and, open, its children.
func (a *app) viewTreeRow(parent string, i int, it *viewItem, depth int, pv *pluginView) {
	p := a.pal
	path := rowPath(it, parent, i)
	open := it.Open
	if o, ok := pv.open[path]; ok {
		open = o
	}
	expanded := ui.NewSignal(open)
	kids := len(it.Children) > 0
	var key any = i
	if it.Key != "" {
		key = it.Key
	}
	ui.Column().Key(key).Style(style.Gap(1)).Children(func() {
		row := a.viewRow("row", it, 2+float32(depth)*viewRowStep, pv)
		row.OnClick(func() {
			pv.sel = path
			a.changed()
			if kids {
				pv.open[path] = !open
				open = !open
				expanded.Set(open)
			}
			if it.OnClick != nil {
				plugins.callHandler(pv.plugin, it.OnClick, nil)
			}
		})
		hovered := ui.NewSignal(false)
		row.OnHover(hovered.Set)
		row.Children(func() {
			if kids {
				ui.Icon(iconChevronRight()).Style(style.FontSize(12), style.TextColor(p.muted), style.NoShrink(true), style.Rotate(func() float32 {
					if expanded.Get() {
						return 90
					}
					return 0
				}), ui.Animate(&ui.Transition{Animation: ui.Snappy}))
			} else {
				ui.Box().Style(style.Width(12), style.NoShrink(true))
			}
			a.viewRowContent(it)
			ui.Show(hovered, func() { a.viewRowActions(it, pv) })
		})
		ui.Show(func() bool { return kids && expanded.Get() }, func() {
			ui.Column().Key("kids").Style(style.Gap(1), style.Overflow(style.Clip)).Style(treeKids).Children(func() {
				for j, ch := range it.Children {
					a.viewTreeRow(path, j, ch, depth+1, pv)
				}
			})
		})
	})
}

// viewEmpty is what a plugin's view shows of nothing to show, as the
// Explorer does of an empty folder: a badge of icon, a plug for none,
// over the text.
func (a *app) viewEmpty(icon, text string) {
	p := a.pal
	ui.Column().Key("empty").Style(style.Padding(24, 16, 16, 16), style.Gap(10), style.Align(style.Center)).Children(func() {
		popUp(ui.Box().Key("badge").Style(style.Width(36), style.Height(36)).Style(style.Radius(18), style.Background(p.text.Alpha(0.06)), style.Justify(style.Center), style.Align(style.Center))).
			Children(func() {
				ui.Icon(namedIcon(icon)).Style(style.FontSize(16), style.TextColor(p.muted))
			})
		ui.Text(text).Style(style.FontSize(12), style.LineHeight(1.45), style.TextColor(p.muted), style.TextAlign(style.Center))
	})
}

// Previews

// previewOf is the preview a plugin declares for a document's file, nil
// for none.
func previewOf(d *document) (*plugin.Plugin, *plugin.PreviewContrib) {
	if plugins == nil || d.path == "" {
		return nil, nil
	}
	base := filepath.Base(d.path)
	for _, p := range plugins.enabled() {
		for i, pr := range p.Contributes.Previews {
			pat := pr.Pattern
			ok, _ := path.Match(pat, base)
			if !ok && strings.Contains(pat, "/") {
				ok, _ = path.Match(strings.TrimPrefix(pat, "**/"), base)
			}
			if !ok && strings.HasPrefix(pat, "**/") {
				ok, _ = path.Match(strings.TrimPrefix(pat, "**/"), base)
			}
			if ok {
				return p, &p.Contributes.Previews[i]
			}
		}
	}
	return nil, nil
}

// pluginPreview is what a preview of a plugin shows: a picture, or a
// tree.
type pluginPreview struct {
	plugin *plugin.Plugin
	id     string
	output string
	tree   *viewNode
	view   *pluginView
	gen    uint64 // refreshes asked for, which render again
}

// previewGen counts the refreshes of each preview plugins asked for.
var previewGen sync.Map // id -> uint64

func (h *pluginHost) refreshPreviews(id string) {
	n, _ := previewGen.Load(id)
	g, _ := n.(uint64)
	previewGen.Store(id, g+1)
	h.redraw()
}

// followPluginPreview renders a document's preview with its plugin once
// its text changed, a moment after the last edit, keeping the last that
// rendered.
func (a *app) followPluginPreview(v *viewer) {
	d := v.doc
	if v.plugin == nil {
		p, pr := previewOf(d)
		if p == nil {
			return
		}
		v.plugin = &pluginPreview{plugin: p, id: pr.ID, output: pr.Output}
		plugins.reg.Activate("onPreview:" + pr.ID)
	}
	pp := v.plugin
	n, _ := previewGen.Load(pp.id)
	gen, _ := n.(uint64)
	if v.loaded && d.buf.Version() == v.version && gen == pp.gen || v.wait != nil || v.drawing {
		return
	}
	render := func() {
		v.wait = nil
		v.drawing = true
		v.loading++
		load, ver, text, file := v.loading, d.buf.Version(), d.buf.String(), d.path
		ctx, cancel := context.WithCancel(context.Background())
		v.cancelLoad = cancel
		bg.Go(func() {
			request, cancel := context.WithTimeout(ctx, plugin.BusyLimit)
			defer cancel()
			res, err := pp.plugin.Request(request, "preview", map[string]any{"id": pp.id, "text": text, "path": file})
			if ctx.Err() != nil {
				return
			}
			a.post(func() {
				if v.loading != load {
					return
				}
				v.cancelPendingLoad()
				v.drawing = false
				v.version, v.loaded, pp.gen = ver, true, gen
				if err != nil {
					v.err = firstLine(err.Error())
					return
				}
				v.err = ""
				var s string
				if json.Unmarshal(res, &s) == nil {
					switch pp.output {
					case "svg":
						pic, err := ui.ParseSVG([]byte(s))
						if err != nil {
							v.err = err.Error()
							return
						}
						w, h := pic.Size()
						if v.src != nil && (v.w != w || v.h != h) {
							v.zoom, v.panX, v.panY = 0, 0, 0
						}
						v.src, v.w, v.h = pic, w, h
						pp.tree = nil
					default:
						pp.tree = &viewNode{Type: "markdown", Text: s}
					}
					return
				}
				var tree viewNode
				if err := json.Unmarshal(res, &tree); err != nil {
					v.err = err.Error()
					return
				}
				pp.tree = &tree
				if pp.view == nil {
					pp.view = &pluginView{plugin: pp.plugin, open: map[string]bool{}}
				}
				pp.view.tree = &tree
			})
		})
	}
	if !v.loaded {
		render()
		return
	}
	a.afterPreview(v, render)
}

// pluginPreviewView draws a plugin preview that shows a tree or Markdown;
// it reports false for a picture, which the viewer draws.
func (a *app) pluginPreviewView(v *viewer, name string) bool {
	pp := v.plugin
	if pp == nil || pp.tree == nil {
		if v.err != "" && v.src == nil {
			p := a.pal
			ui.Column().Key("plugin-preview-err").Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.Background(p.editor)).Children(func() {
				ui.Icon(iconTriangleAlert()).Style(style.FontSize(24), style.TextColor(p.faint))
				ui.Text(v.err).Style(style.FontSize(12.5), style.TextColor(p.muted), style.Margin(10, 0, 0, 0), style.MaxWidth(style.Percent(80)), style.TextAlign(style.Center))
			})
			return true
		}
		return false
	}
	p := a.pal
	if pp.view == nil {
		pp.view = &pluginView{plugin: pp.plugin, open: map[string]bool{}, tree: pp.tree}
	}
	ui.ScrollView().Key("plugin-preview").Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.editor), style.Padding(editorPadY*2, textPadR)).Label(locales.PreviewLabel(name)).Children(func() {
		a.drawViewNode("pp", pp.tree, pp.view)
	})
	return true
}

// Webviews

// webviewState is a plugin's webview open in the windows: its page in
// each, made as the window first shows it.
type webviewState struct {
	plugin  *plugin.Plugin
	contrib plugin.WebviewContrib
	title   string
	pages   map[*mygo.Window]*mygo.WebView
}

var webviews = struct {
	sync.Mutex
	open map[string]*webviewState
	// gen counts the webviews opened and closed.
	gen uint64
}{open: map[string]*webviewState{}}

func (h *pluginHost) webviewOpen(id string) bool {
	webviews.Lock()
	defer webviews.Unlock()
	return webviews.open[id] != nil
}

// webviewBridge is the script every webview page has: lidelle.post sends a
// message to the plugin, lidelle.onMessage hears its messages.
const webviewBridge = `(function(){
  const fns = [];
  window.lidelle = {
    post(message) { location.href = "lidelle-message:" + encodeURIComponent(JSON.stringify(message ?? null)); },
    onMessage(fn) { fns.push(fn); },
    __receive(message) { for (const fn of fns) { try { fn(message); } catch (e) { console.error(e); } } },
  };
})();`

// webviewCall opens, messages and closes a plugin's webviews.
func (h *pluginHost) webviewCall(p *plugin.Plugin, method, id, title string, raw json.RawMessage) (any, error) {
	var contrib *plugin.WebviewContrib
	for i, w := range p.Contributes.Webviews {
		if w.ID == id {
			contrib = &p.Contributes.Webviews[i]
		}
	}
	if contrib == nil {
		return nil, fmt.Errorf("webview %s is not in plugin.json", id)
	}
	switch method {
	case "webview.open":
		webviews.Lock()
		st := webviews.open[id]
		if st == nil {
			st = &webviewState{plugin: p, contrib: *contrib, pages: map[*mygo.Window]*mygo.WebView{}}
			webviews.open[id] = st
			webviews.gen++
		}
		if title != "" {
			st.title = title
		}
		webviews.Unlock()
		return h.main(func(a *app) (any, error) {
			a.showPluginView(id)
			return nil, nil
		})
	case "webview.post":
		var args struct {
			Message json.RawMessage `json:"message"`
		}
		json.Unmarshal(raw, &args)
		webviews.Lock()
		st := webviews.open[id]
		var pages []*mygo.WebView
		if st != nil {
			for _, wv := range st.pages {
				pages = append(pages, wv)
			}
		}
		webviews.Unlock()
		if st == nil {
			return nil, errors.New("the webview is not open")
		}
		msg := string(args.Message)
		if msg == "" {
			msg = "null"
		}
		for _, wv := range pages {
			wv.Page().Eval("window.lidelle && window.lidelle.__receive(" + msg + ")")
		}
		return nil, nil
	case "webview.close":
		webviews.Lock()
		st := webviews.open[id]
		delete(webviews.open, id)
		webviews.gen++
		webviews.Unlock()
		if st != nil {
			for _, wv := range st.pages {
				wv.Destroy()
			}
		}
		h.main(func(a *app) (any, error) {
			for _, a := range h.apps() {
				if a.pluginSidebarView() == id {
					a.showExplorer()
				}
			}
			return nil, nil
		})
		return nil, nil
	}
	return nil, nil
}

// webviewSlot draws a webview in the sidebar, making its page in the
// window first.
func (a *app) webviewSlot(slot *pluginSlot) {
	p := a.pal
	h, ok := a.host.(*desktop)
	if !ok || h.f == nil || h.f.win == nil {
		return
	}
	webviews.Lock()
	st := webviews.open[slot.id]
	var wv *mygo.WebView
	if st != nil {
		wv = st.pages[h.f.win]
	}
	webviews.Unlock()
	if st == nil {
		return
	}
	if wv == nil {
		var err error
		wv, err = a.newPluginWebview(h.f.win, st)
		if err != nil {
			ui.Text(locales.PluginWebviewFailed(err.Error())).Style(style.FontSize(12), style.TextColor(p.dangerFg), style.Padding(12, 16))
			return
		}
		webviews.Lock()
		st.pages[h.f.win] = wv
		webviews.Unlock()
	}
	ui.WebView(wv).Key("webview:" + slot.id).Style(style.Grow(1))
}

// newPluginWebview makes the page of a plugin's webview in a window: its
// HTML, from the plugin's folder, with the bridge to the plugin.
func (a *app) newPluginWebview(win *mygo.Window, st *webviewState) (*mygo.WebView, error) {
	html, err := fs.ReadFile(st.plugin.FS(), path.Clean(st.contrib.Path))
	if err != nil {
		return nil, err
	}
	wv, err := win.NewWebView(mygo.WebViewOptions{Page: mygo.PageOptions{PreloadScript: webviewBridge}})
	if err != nil {
		return nil, err
	}
	pg := wv.Page()
	pl := st.plugin
	pg.OnWillNavigate(func(e *mygo.NavigateEvent) {
		data, ok := strings.CutPrefix(e.URL, "lidelle-message:")
		if !ok {
			return
		}
		e.PreventDefault()
		msg, err := url.PathUnescape(data)
		if err != nil {
			return
		}
		bg.Go(func() {
			ctx, cancel := context.WithTimeout(context.Background(), plugin.BusyLimit)
			defer cancel()
			pl.Request(ctx, "webview", map[string]any{"id": st.contrib.ID, "message": json.RawMessage(msg)})
		})
	})
	base := ""
	if pl.Dir != "" {
		base = (&url.URL{Scheme: "file", Path: filepath.ToSlash(filepath.Join(pl.Dir, path.Dir(st.contrib.Path))) + "/"}).String()
	}
	pg.LoadHTML(string(html), base)
	return wv, nil
}
