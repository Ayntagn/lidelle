package main

import (
	"cmp"
	"strings"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/workspace"
	"lidelle/locales"
)

// pickItem is an item of a plugin's pick box.
type pickItem struct {
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
	Detail      string `json:"detail,omitempty"`
	Icon        string `json:"icon,omitempty"`

	// icon is the icon Icon names, found as the box opens.
	icon *ui.SVG
	// current marks the item that is in effect now, checked at its end.
	current bool
}

// pluginPicker is the box a plugin's window.pick shows, found by label as
// quick open finds files.
type pluginPicker struct {
	open        bool
	query       string
	sel         int
	items       []pickItem
	labels      []string
	placeholder string
	initial     int // the item chosen as the box opens
	results     []workspace.Match
	shown       string
	stale       bool
	icon        *ui.SVG
	shook       time.Time
	done        func(i int) // the item's index, -1 for none
}

// openPluginPicker shows a plugin's items; done gets the index of the one
// chosen, or -1. A box it replaces answers -1 once the new state is set.
func (a *app) openPluginPicker(items []pickItem, placeholder string, done func(int)) {
	a.cancelEditorFocus()
	a.picksOpened++
	next := pluginPicker{open: true, placeholder: placeholder, icon: iconPlug(), done: done}
	next.setItems(items)
	if previous := a.replacePluginPicker(next); previous != nil {
		previous(-1)
	}
	a.invalidate()
}

func (pk *pluginPicker) setItems(items []pickItem) {
	labels := make([]string, len(items))
	for i, it := range items {
		if it.Icon != "" {
			items[i].icon = namedIcon(it.Icon)
		}
		labels[i] = it.Label
		if it.Description != "" {
			labels[i] += " " + it.Description
		}
	}
	pk.items, pk.labels, pk.stale = items, labels, true
}

// replacePluginPicker detaches the old state before its callback can open
// another picker.
func (a *app) replacePluginPicker(next pluginPicker) func(int) {
	done := a.pluginPick.done
	a.pluginPick = next
	return done
}

func (a *app) closePluginPicker(chosen int) {
	if !a.pluginPick.open {
		return
	}
	wave := a.wave2bPickerOpen()
	done := a.replacePluginPicker(pluginPicker{})
	if a.focus != paneTerminal && !wave {
		a.focusColumn()
	}
	if done != nil {
		done(chosen)
	}
}

func (a *app) pluginPickerView() {
	ui.DynamicOn(func() int {
		a.uiChanges()
		if a.pluginPick.open {
			return a.picksOpened
		}
		return 0
	}, func(opened int) {
		if opened != 0 {
			a.mountPluginPicker(opened)
		}
	})
}

func (a *app) mountPluginPicker(opened int) {
	c := ui.Current()
	pk := &a.pluginPick
	query := ui.NewSignal(pk.query)
	result := ui.NewSignalFunc([]workspace.Match(nil), nil)
	sel := ui.NewSignal(pk.sel)
	refresh := func() {
		q := strings.TrimSpace(query.Peek())
		if q == "" {
			pk.results = make([]workspace.Match, len(pk.items))
			for i := range pk.results {
				pk.results[i].Index = i
			}
		} else {
			pk.results = workspace.Fuzzy(pk.labels, q, 200)
		}
		pk.shown, pk.stale = query.Peek(), false
		pk.sel = 0
		if q == "" && pk.initial > 0 && pk.initial < len(pk.results) {
			pk.sel = pk.initial
		}
		result.Set(pk.results)
		sel.Set(pk.sel)
	}
	close := func(i int) {
		if pk.open && a.picksOpened == opened {
			a.closePluginPicker(i)
			a.changed()
		}
	}
	shakeX := ui.NewAnimated(float32(0), motionAnimation(shakeFor))
	choose := func() {
		if i := sel.Peek(); i >= 0 && i < len(pk.results) {
			close(pk.results[i].Index)
		} else {
			pk.shook = c.Now()
			shakeX.Play(shakeFrames(0))
		}
	}
	ui.Watch(query.Get, func(q, _ string) {
		pk.query = q
		refresh()
	})
	ui.Watch(a.uiChanges, func(_, _ uint64) {
		if pk.stale && a.picksOpened == opened {
			refresh()
		}
	})
	a.modalSheet(func() bool { close(-1); return true }, func(box ui.Element) {
		box.Style(s.Width(600), s.Overflow(s.Clip), ui.LivePose(ui.AnimatedPose{X: shakeX})).Label(pk.placeholder)
		box.Children(func() {
			var list *ui.ListElement[workspace.Match, int]
			ui.Row().Style(s.Padding(10, 14), s.Gap(10), s.Align(s.Center), s.BorderColor(s.Palette.Border), s.BorderWidth(0, 0, 1, 0)).Children(func() {
				ui.Icon(pk.icon).Style(s.FontSize(15), s.TextColor(s.Palette.TextMuted))
				in := ui.TextInputBase(query).Placeholder(pk.placeholder).OnSubmit(choose)
				a.textKeys(in.Element).Key("plugin-pick-input").Style(s.Grow(1), s.FontSize(14)).AutoFocus().
					Label(pk.placeholder).OnKey(func(e ui.KeyEvent) bool {
					step := 1
					switch e.Key {
					case ui.KeyUp:
						step = -1
					case ui.KeyDown:
					default:
						return false
					}
					if len(pk.results) != 0 {
						pk.sel = min(max(sel.Peek()+step, 0), len(pk.results)-1)
						sel.Set(pk.sel)
						if list != nil {
							list.ScrollTo(pk.sel, 0)
						}
					}
					return true
				})
			})
			ui.Show(func() bool { return len(result.Get()) == 0 }, func() {
				ui.Text(func() string {
					a.uiChanges()
					return cmp.Or(a.wave2bPickerEmpty(), locales.PluginPickNoMatches())
				}).Style(s.FontSize(13), s.TextColor(s.Palette.TextMuted), s.Padding(12, 16))
			})
			list = ui.List(result, func(m workspace.Match) int { return m.Index }, func(m workspace.Match, row ui.ListRow) {
				a.pluginPickRow(row.Index, m, sel, close)
			}).Style(s.Height(func() s.Length { return s.Length(min(380, 12+40*len(result.Get()))) }), s.Padding(6)).
				OnActivate(func(m workspace.Match) { close(m.Index) })
			list.Element.Key("plugin-pick-results").Hidden(func() bool { return len(result.Get()) == 0 })
			ui.Watch(sel.Get, func(i, _ int) {
				if i >= 0 && i < len(pk.results) {
					list.ScrollTo(i, 0)
				}
			})
			a.quickFooter(false, locales.QuickChooseAction(), "", false, false)
		})
	})
}

// pluginPickRow is an item of a plugin's pick box, the i-th found, as a
// command of the palette is: its icon, its label with the characters the
// query matched in the accent color, what it says beside it, and its
// detail below.
func (a *app) pluginPickRow(index func() int, m workspace.Match, sel *ui.Signal[int], choose func(int)) {
	p := a.pal
	pk := &a.pluginPick
	it := &pk.items[m.Index]
	row := ui.ButtonBase().Key(m.Index).Style(s.MinHeight(30), s.Padding(5, 10), s.Gap(10), s.Radius(6), s.Justify(s.Start), s.Align(s.Center)).Label(it.Label)
	secondary := legible(p.muted, p.dark, p.surface, p.active.Over(p.surface), p.hover.Over(p.surface)).Mix(p.text, 0.12)
	row.Style(hoverFade, s.Hover(s.Background(p.hover))).OnClick(func() { choose(m.Index) })
	row.Children(func() {
		ui.Show(func() bool { return index() == sel.Get() }, func() { a.pickMark(true) })
		if it.icon != nil {
			ui.Icon(it.icon).Style(s.FontSize(14), s.TextColor(secondary), s.NoShrink(true))
		}
		ui.Column().Style(s.Gap(1), s.Grow(1), s.Shrink(1), s.MinWidth(0)).Children(func() {
			ui.Row().Style(s.Gap(8), s.Align(s.Baseline)).Children(func() {
				ui.Spans(a.matchSpans(it.Label, 0, m.Positions, p.text)).Style(s.FontSize(13), s.SingleLine(true), s.NoShrink(true))
				if it.Description != "" {
					ui.Text(it.Description).Style(s.FontSize(12), s.TextColor(secondary), s.SingleLine(true), s.Shrink(1), s.MinWidth(0))
				}
			})
			if it.Detail != "" {
				ui.Text(it.Detail).Style(s.FontSize(11.5), s.TextColor(secondary), s.SingleLine(true))
			}
		})
		if it.current {
			ui.Icon(iconCheck()).Style(s.FontSize(14), s.TextColor(p.accent), s.NoShrink(true))
		}
	})
}

// namedIcon is the icon a plugin names, of Lidelle's own: a plug for a name
// it does not know.
func namedIcon(name string) *ui.SVG {
	switch strings.ToLower(name) {
	case "check", "done":
		return iconCheck()
	case "x", "close":
		return iconX()
	case "plus", "add":
		return iconPlus()
	case "minus":
		return iconMinus()
	case "file":
		return iconFile()
	case "code", "file-code":
		return iconFileCode()
	case "text", "file-text":
		return iconFileText()
	case "folder":
		return iconFolder()
	case "search":
		return iconSearch()
	case "star":
		return iconStar()
	case "info":
		return iconInfo()
	case "warning", "alert":
		return iconTriangleAlert()
	case "error":
		return iconOctagonAlert()
	case "trash", "delete":
		return iconTrash()
	case "refresh", "reload":
		return iconRefresh()
	case "settings", "gear":
		return iconSettings()
	case "terminal":
		return iconTerminal()
	case "branch", "git":
		return iconBranch()
	case "commit":
		return iconCommit()
	case "tag":
		return iconTag()
	case "clock", "time":
		return iconClock()
	case "lightbulb", "idea":
		return iconLightbulb()
	case "sparkles", "ai":
		return iconSparkles()
	case "comment", "message":
		return iconComment()
	case "copy":
		return iconCopy()
	case "external", "link":
		return iconExternal()
	case "pencil", "edit":
		return iconPencil()
	case "list", "tree":
		return iconListTree()
	case "function":
		return iconFunction()
	case "hash":
		return iconHash()
	case "lock":
		return iconLock()
	case "server":
		return iconServer()
	case "cloud":
		return iconCloud()
	case "send":
		return iconSend()
	case "keyboard":
		return iconKeyboard()
	case "box", "package":
		return iconBox()
	case "braces", "json":
		return iconBraces()
	case "download":
		return iconDownload()
	case "image":
		return iconImage()
	}
	return iconPlug()
}
