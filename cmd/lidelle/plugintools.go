package main

import (
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/plugin"
	"lidelle/locales"
)

// Two tools of the plugins, each in a tab of its own: Running Plugins, a
// table of how each plugin is doing, read again every second while it
// shows, and the Plugin Log, what every plugin logged, as it comes.

// toolKind is which tool a tool tab shows.
type toolKind int

const (
	toolRunning toolKind = iota
	toolLog
)

// toolView is a tab of a tool of the plugins.
type toolView struct {
	kind      toolKind
	pane      ui.Element
	focusNext bool
	run       runningView
	log       logView
}

// newToolView makes the tab of a tool.
func newToolView(kind toolKind) *toolView {
	v := &toolView{kind: kind}
	v.run.hist = map[string]*memHistory{}
	l := &v.log
	l.levels = logAllLevels
	l.scroll = ui.NewScrollState()
	return v
}

func (v *toolView) name() string {
	if v.kind == toolLog {
		return locales.PluginLogTitle()
	}
	return locales.PluginRunningTitle()
}

func (v *toolView) icon() *ui.SVG {
	if v.kind == toolLog {
		return iconScrollText()
	}
	return iconActivity()
}

// clone is the tool again, for another column: as filtered and sorted.
func (v *toolView) clone() *toolView {
	n := newToolView(v.kind)
	n.run.sort, n.run.desc = v.run.sort, v.run.desc
	n.log.plugin, n.log.levels, n.log.query = v.log.plugin, v.log.levels, v.log.query
	return n
}

// showTool shows the tab of a tool, opening it in the file column unless
// a column has it already.
func (a *app) showTool(kind toolKind) *toolView {
	for _, col := range a.cols {
		for i, t := range col.tabs {
			if t.tool != nil && t.tool.kind == kind {
				a.activate(col, i, true)
				return t.tool
			}
		}
	}
	col := a.fileColumn()
	v := newToolView(kind)
	at := min(col.active+1, len(col.tabs))
	at = a.addTab(col, at, &colTab{tool: v})
	a.activate(col, at, true)
	return v
}

// showRunningPlugins shows the table of the plugins.
func (a *app) showRunningPlugins() { a.showTool(toolRunning) }

// showPluginLog shows the log of every plugin.
func (a *app) showPluginLog() { a.showPluginLogOf(nil) }

// showPluginLogOf shows the log of the plugin p, of every plugin for nil.
func (a *app) showPluginLogOf(p *plugin.Plugin) {
	v := a.showTool(toolLog)
	name := ""
	if p != nil {
		name = p.Name
	}
	v.log.plugin = name
	v.log.scroll.ScrollTo(0, math.MaxFloat32)
	a.invalidate()
}

// logShown draws the window anew as lines come, while it shows the log.
func (a *app) logShown() {
	for _, col := range a.cols {
		if t := col.tab(); t != nil && t.tool != nil && t.tool.kind == toolLog {
			a.invalidate()
			return
		}
	}
}

// toolViewUI draws the tab of a tool.
func (a *app) toolViewUI(v *toolView) {
	p := a.pal
	pane := ui.Column().Key("tool").Ref(&v.pane).Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.editor)).Focusable().FocusRing(false)
	if v.focusNext {
		pane.AutoFocus()
		v.focusNext = false
	}
	pane.Children(func() {
		if plugins == nil {
			a.toolEmpty("tool-none", iconPlug(), locales.PluginsNotStarted(), "", nil)
			return
		}
		if v.kind == toolLog {
			a.logViewUI(v)
		} else {
			a.runningViewUI(v)
		}
	})
}

// toolBar is the bar along the top of a tool, over its content.
func (a *app) toolBar(body func()) {
	p := a.pal
	ui.Row().Key("tool-bar").Style(style.Height(40), style.Padding(0, 10, 0, 14), style.Gap(8), style.Align(style.Center), style.NoShrink(true), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(body)
}

// toolButton is a button of a tool's bar: an icon and its label.
func (a *app) toolButton(key string, icon *ui.SVG, label string) ui.Element {
	p := a.pal
	b := ui.ButtonBase().Key(key).Style(style.Height(26), style.Padding(0, 9, 0, 7), style.Gap(6), style.Radius(6), style.Align(style.Center), style.NoShrink(true)).
		Label(label).Tooltip(label)
	col := p.muted
	b.Style(style.Hover(style.Background(p.hover)), style.Pressed(style.Background(p.hover)))
	b.Style(hoverFade)
	pressPose(b)
	b.Children(func() {
		ui.Icon(icon).Key("icon").Style(style.FontSize(13), style.TextColor(col)).ContentTransition(ui.ContentTransition{})
		ui.Text(label).Key("label").Style(style.FontSize(12), style.TextColor(col), style.SingleLine(true)).Style(hoverFade)
	})
	return b
}

// toolEmpty is what a tool shows of nothing: a badge of icon over the
// text, and a button of action, when it has one.
func (a *app) toolEmpty(key string, icon *ui.SVG, text, action string, do func()) {
	p := a.pal
	ui.Column().Key(key).Style(style.Grow(1), style.Padding(24), style.Gap(12), style.Justify(style.Center), style.Align(style.Center)).Children(func() {
		popUp(ui.Box().Key("badge").Style(style.Width(44), style.Height(44)).Style(style.Radius(22), style.Background(p.text.Alpha(0.06)), style.Justify(style.Center), style.Align(style.Center))).
			Children(func() {
				ui.Icon(icon).Style(style.FontSize(19), style.TextColor(p.muted))
			})
		ui.Text(text).Style(style.FontSize(12.5), style.LineHeight(1.45), style.TextColor(p.muted), style.TextAlign(style.Center), style.MaxWidth(360))
		if action != "" {
			b := ui.Button(action).Key("action").Style(style.FontSize(12), style.Padding(3, 12))
			pressPose(b)
			b.OnClick(func() {
				do()
			})
		}
	})
}

// Running Plugins

// runningEvery is how often Running Plugins reads how the plugins are
// doing, while it shows.
const runningEvery = time.Second

// memSamples is how many readings of its memory a plugin's spark line
// shows: the last half minute.
const memSamples = 30

// runCol is a column of Running Plugins.
type runCol int

const (
	runName runCol = iota
	runVersion
	runState
	runCPU
	runMemory
	runStarted
	runCrashes
	runError
)

// runColumn is how a column of Running Plugins shows: its width, 0 for
// a share of the room the others leave, whether its values are numbers,
// aligned at the end, and the least width of the table that shows it.
type runColumn struct {
	col      runCol
	width    float32
	end      bool
	least    float32
	sortable bool
}

var runColumns = [...]runColumn{
	{runName, 0, false, 0, true},
	{runVersion, 78, false, 700, true},
	{runState, 96, false, 0, true},
	{runCPU, 78, true, 0, true},
	{runMemory, 136, true, 480, true},
	{runStarted, 82, true, 800, true},
	{runCrashes, 74, true, 600, true},
	{runError, 0, false, 940, false},
}

// runActionsW is the width of a row's buttons, at its end.
const runActionsW = 4*24 + 3*2 + 8

// runningView is what Running Plugins keeps: the plugins as last read,
// at, sorted by sort, and the memory each held of late.
type runningView struct {
	rows    []runRow
	at      time.Time
	sort    runCol
	desc    bool
	hist    map[string]*memHistory
	active  int
	total   int64
	palette *palette
}

// runRow is a plugin as Running Plugins read it, its values as they show.
type runRow struct {
	pl                                 *plugin.Plugin
	st                                 plugin.Stats
	rank                               int
	state                              string
	cpu, mem, started, crashes, errMsg string
}

// memHistory is the memory a plugin held at its last readings, in a ring.
type memHistory struct {
	vals [memSamples]float32
	n    int
	pts  [memSamples][2]float32
}

func (h *memHistory) add(v float32) {
	if h.n == memSamples {
		copy(h.vals[:], h.vals[1:])
		h.vals[memSamples-1] = v
		return
	}
	h.vals[h.n] = v
	h.n++
}

// refresh reads how the plugins are doing.
func (r *runningView) refresh() {
	r.rows = r.rows[:0]
	r.active, r.total = 0, 0
	all := plugins.reg.Plugins()
	for name := range r.hist {
		if !slices.ContainsFunc(all, func(p *plugin.Plugin) bool { return p.Name == name }) {
			delete(r.hist, name)
		}
	}
	for _, pl := range all {
		st := pl.Stats()
		row := runRow{pl: pl, st: st, cpu: "—", mem: "—", started: "—", crashes: strconv.Itoa(st.Crashes), errMsg: firstLine(st.Err)}
		row.rank, row.state = stateOf(st)
		if st.Active {
			r.active++
			r.total += st.Memory
			row.cpu = shortDuration(st.CPU)
			row.mem = byteSize(st.Memory)
			if !st.StartedAt.IsZero() {
				row.started = st.StartedAt.Format("15:04:05")
			}
		}
		h := r.hist[pl.Name]
		if h == nil {
			h = &memHistory{}
			r.hist[pl.Name] = h
		}
		if st.Active {
			h.add(float32(st.Memory))
		} else {
			h.add(0)
		}
		r.rows = append(r.rows, row)
	}
	r.sortRows()
}

// stateOf is the state of a plugin in a word, and its place as the rows
// are sorted by it: the plugins running first, those in trouble next.
func stateOf(st plugin.Stats) (int, string) {
	switch st.State {
	case plugin.StateRunning:
		return 0, locales.RunningStateRunning()
	case plugin.StateCrashed:
		return 1, locales.RunningStateCrashed()
	case plugin.StateOff:
		return 5, locales.PluginsOff()
	case plugin.StateStatic:
		return 4, locales.RunningStateStatic()
	}
	// Starting, or waiting for its first call: in trouble when it has
	// failed, or cannot be read.
	if st.Err != "" {
		return 2, locales.PluginsIdle()
	}
	return 3, locales.PluginsIdle()
}

// stateColor is the color of a row's dot and its state.
func (r *runRow) stateColor(p *palette) style.Color {
	switch r.rank {
	case 0:
		return p.addedFg
	case 1, 2:
		return p.dangerFg
	case 4:
		return p.accent
	}
	return p.faint
}

// sortRows sorts the rows by the column chosen, then by their names.
func (r *runningView) sortRows() {
	slices.SortStableFunc(r.rows, func(x, y runRow) int {
		n := 0
		switch r.sort {
		case runVersion:
			n = strings.Compare(x.pl.Version, y.pl.Version)
		case runState:
			n = x.rank - y.rank
		case runCPU:
			n = cmpOf(x.st.CPU, y.st.CPU)
		case runMemory:
			n = cmpOf(x.st.Memory, y.st.Memory)
		case runStarted:
			n = x.st.StartedAt.Compare(y.st.StartedAt)
		case runCrashes:
			n = x.st.Crashes - y.st.Crashes
		}
		if r.desc {
			n = -n
		}
		if n == 0 {
			n = strings.Compare(strings.ToLower(x.pl.Title()), strings.ToLower(y.pl.Title()))
			if r.desc && r.sort == runName {
				n = -n
			}
		}
		return n
	})
}

func cmpOf[T int64 | time.Duration](x, y T) int {
	switch {
	case x < y:
		return -1
	case x > y:
		return 1
	}
	return 0
}

// colTitle is the head of a column.
func (col runCol) title() string {
	switch col {
	case runName:
		return locales.RunningColPlugin()
	case runVersion:
		return locales.RunningColVersion()
	case runState:
		return locales.RunningColState()
	case runCPU:
		return locales.RunningColCPU()
	case runMemory:
		return locales.RunningColMemory()
	case runStarted:
		return locales.RunningColStarted()
	case runCrashes:
		return locales.RunningColCrashes()
	}
	return locales.RunningColError()
}

// runningViewUI is Running Plugins: its bar, then the table.
func (a *app) runningViewUI(v *toolView) {
	c := ui.Current()
	r := &v.run
	var cancel func()
	var refresh func()
	refresh = func() {
		r.refresh()
		r.at, r.palette = c.Now(), a.pal
		a.changed()
		cancel = c.After(runningEvery, refresh)
	}
	ui.OnCleanup(func() {
		if cancel != nil {
			cancel()
		}
	})
	r.refresh()
	cancel = c.After(runningEvery, refresh)
	ui.Dynamic(func() {
		a.uiChanges()
		p := a.pal
		a.toolBar(func() {
			ui.Icon(iconActivity()).Style(style.FontSize(14), style.TextColor(p.accent), style.NoShrink(true))
			ui.Text(locales.RunningCount(len(r.rows))).Style(style.FontSize(12.5), style.FontWeight(600), style.TextColor(p.text), style.SingleLine(true), style.NoShrink(true))
			dot := func() {
				ui.Text("·").Style(style.FontSize(12), style.TextColor(p.faint), style.NoShrink(true))
			}
			dot()
			ui.Row().Key("active").Style(style.Gap(5), style.Align(style.Center), style.NoShrink(true)).Children(func() {
				col := p.faint
				if r.active > 0 {
					col = p.addedFg
				}
				ui.Box().Key("dot").Style(style.Width(6), style.Height(6)).Style(style.Radius(3), style.Background(col)).Style(hoverFade)
				ui.Text(locales.RunningActive(strconv.Itoa(r.active))).Key("n").Style(style.FontSize(12), style.FontFeatures("tnum"), style.TextColor(p.muted), style.SingleLine(true)).
					ContentTransition(ui.ContentTransition{Numeric: true})
			})
			if r.total > 0 {
				dot()
				ui.Text(locales.RunningMemoryTotal(byteSize(r.total))).Key("total").Style(style.FontSize(12), style.FontFeatures("tnum"), style.TextColor(p.muted), style.SingleLine(true), style.Shrink(1), style.MinWidth(0)).ContentTransition(ui.ContentTransition{Numeric: true})
			}
			ui.Spacer()
			a.toolButton("reload", iconRefresh(), locales.CmdPluginsReload()).OnClick(func() {
				go plugins.reloadAll()
			})
			a.toolButton("manage", iconSettings(), strings.TrimSuffix(locales.CmdPluginsManage(), "…")).OnClick(func() {
				a.post(func() { a.host.showSettings(prefsPlugins, "") })
			})
		})
	})
	ui.Show(func() bool { a.uiChanges(); return len(r.rows) == 0 }, func() {
		a.toolEmpty("running-none", iconPlug(), locales.RunningNone(), locales.CmdPluginsManage(), func() { a.host.showSettings(prefsPlugins, "") })
	})
	table := ui.Column().Key("running-table").Style(style.Grow(1), style.MinHeight(0)).Hidden(func() bool { a.uiChanges(); return len(r.rows) == 0 })
	width := table.Size()
	table.Children(func() {
		ui.DynamicOn(func() struct {
			width   float32
			sort    runCol
			desc    bool
			palette *palette
		} {
			a.uiChanges()
			return struct {
				width   float32
				sort    runCol
				desc    bool
				palette *palette
			}{width.Get().Width, r.sort, r.desc, a.pal}
		}, func(k struct {
			width   float32
			sort    runCol
			desc    bool
			palette *palette
		}) {
			a.runningHead(r, k.width)
		})
		ui.ScrollView().Key("running-rows").Style(style.Grow(1), style.MinHeight(0)).Children(func() {
			ui.Column().Key("rows").Style(style.Padding(4, 8, 12, 8), style.Gap(1)).Children(func() {
				ui.For(func() []runRow { a.uiChanges(); return r.rows }, func(row runRow) string { return row.pl.Name }, func(row runRow) {
					ui.DynamicOn(func() float32 { return width.Get().Width }, func(w float32) { a.runningRow(r, &row, w) })
				})
			})
		})
	})
}

// runShows reports whether a table width wide shows the column, all
// before the first layout gives it its width.
func runShows(col *runColumn, width float32) bool { return width == 0 || width >= col.least }

// runCell is a cell of the table, in the column's place.
func runCell(col *runColumn) ui.Element {
	cell := ui.Row().Key(col.col).Style(style.Padding(0, 8), style.Gap(6), style.Align(style.Center), style.MinWidth(0))
	if col.width > 0 {
		cell.Style(style.Width(col.width)).Style(style.NoShrink(true))
	} else {
		cell.Style(style.Grow(1)).Style(style.Basis(0)).Style(style.Shrink(1))
	}
	if col.col == runError {
		cell.Style(style.Grow(1.3))
	}
	if col.end {
		cell.Style(style.Justify(style.End))
	}
	return cell
}

// runningHead is the head of the table: a click on a column sorts by
// it, and again the other way.
func (a *app) runningHead(r *runningView, width float32) {
	p := a.pal
	ui.Row().Key("running-head").Style(style.Height(30), style.Padding(0, 20, 0, 20), style.Align(style.Stretch), style.NoShrink(true), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(func() {
		for i := range runColumns {
			col := &runColumns[i]
			if !runShows(col, width) {
				continue
			}
			on := r.sort == col.col
			if !col.sortable {
				runCell(col).Children(func() {
					ui.Text(col.col.title()).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(p.faint), style.SingleLine(true))
				})
				continue
			}
			b := ui.ButtonBase().Key(col.col).Style(style.Padding(0, 8), style.Gap(4), style.Align(style.Center), style.MinWidth(0)).Label(col.col.title())
			if col.width > 0 {
				b.Style(style.Width(col.width)).Style(style.Shrink(0))
			} else {
				b.Style(style.Grow(1)).Style(style.Basis(0)).Style(style.Shrink(1))
			}
			if col.end {
				b.Style(style.Justify(style.End))
			} else {
				b.Style(style.Justify(style.Start))
			}
			tint := p.faint
			if on {
				tint = p.text
			}
			b.Children(func() {
				ui.Text(col.col.title()).Key("title").Style(style.FontSize(11), style.FontWeight(600), style.TextColor(tint), style.SingleLine(true), style.Shrink(1), style.MinWidth(0)).Style(hoverFade)
				if on {
					turn := float32(0)
					if r.desc {
						turn = 180
					}
					ui.Icon(iconArrowUp()).Key("arrow").Style(style.FontSize(11), style.TextColor(p.accent), style.NoShrink(true)).
						Style(style.Rotate(turn), revealFade, ui.Animate(&ui.Transition{Animation: ui.Snappy}))
				}
			})
			b.OnClick(func() {
				if on {
					r.desc = !r.desc
				} else {
					// Numbers read best the largest first.
					r.sort, r.desc = col.col, col.end
				}
				r.sortRows()
				a.changed()
			})
		}
		ui.Box().Key("actions").Style(style.Width(runActionsW), style.NoShrink(true))
	})
}

// runRowMotion is how a row of the table follows the pointer, and moves
// to its place as the rows are sorted again.
var runRowMotion = ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Position: true, Colors: true})

// runningRow is a plugin of the table, with its buttons at the end while
// the pointer is over it.
func (a *app) runningRow(r *runningView, row *runRow, width float32) {
	p := a.pal
	pl := row.pl
	el := ui.Row().Key(pl.Name).Style(style.Height(38), style.Padding(0, 12), style.Radius(6), style.Align(style.Center))
	hovered := ui.NewSignal(false)
	el.OnHover(hovered.Set).Style(style.Hover(style.Background(p.hover)))
	el.Style(runRowMotion)
	el.ContextMenu(func(m *ui.Menu) { a.runningMenu(m, row) })
	mono := a.settings.FontFamily
	tint := row.stateColor(p)
	el.Children(func() {
		for i := range runColumns {
			col := &runColumns[i]
			if !runShows(col, width) {
				continue
			}
			runCell(col).Children(func() {
				num := func(key, s string, color style.Color) {
					ui.Text(s).Key(key).Style(style.FontSize(12), style.FontFeatures("tnum"), style.TextColor(color), style.SingleLine(true), style.NoShrink(true)).
						ContentTransition(ui.ContentTransition{Numeric: true})
				}
				switch col.col {
				case runName:
					ui.Box().Key("dot").Style(style.Width(7), style.Height(7)).Style(style.Radius(3.5), style.NoShrink(true), style.Background(tint)).Style(hoverFade)
					ui.Text(pl.Title()).Key("title").Style(style.FontSize(13), style.FontWeight(500), style.TextColor(p.text), style.SingleLine(true), style.Shrink(1), style.MinWidth(24))
					if pl.Title() != pl.Name {
						ui.Text(pl.Name).Key("name").Style(style.Font(mono), style.FontSize(11), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1000), style.MinWidth(0))
					}
				case runVersion:
					ui.Text(pl.Version).Style(style.Font(mono), style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
				case runState:
					ui.Text(row.state).Key("state").Style(style.FontSize(12), style.TextColor(tint), style.SingleLine(true), style.Shrink(1), style.MinWidth(0)).
						ContentTransition(ui.ContentTransition{})
				case runCPU:
					num("cpu", row.cpu, p.text)
				case runMemory:
					a.sparkline(r.hist[pl.Name], tint)
					num("mem", row.mem, p.text)
				case runStarted:
					num("started", row.started, p.muted)
				case runCrashes:
					color := p.faint
					if row.st.Crashes > 0 {
						color = p.dangerFg
					}
					num("crashes", row.crashes, color)
				case runError:
					if row.errMsg != "" {
						ui.Icon(iconOctagonAlert()).Style(style.FontSize(12), style.TextColor(p.dangerFg), style.NoShrink(true))
						ui.Text(row.errMsg).Style(style.FontSize(12), style.TextColor(p.dangerFg), style.SingleLine(true), style.Shrink(1), style.MinWidth(0)).Tooltip(row.st.Err)
					}
				}
			})
		}
		ui.Row().Key("actions").Style(style.Width(runActionsW), style.NoShrink(true), style.Gap(2), style.Justify(style.End), style.Align(style.Center)).Children(func() {
			ui.Show(hovered, func() {
				acts := pl.HasCode() && !pl.Script
				off := row.st.Disabled
				if acts && !off {
					a.rowAction("restart", iconRefresh(), locales.RunningRestart()).OnClick(func() { go plugins.restart(pl.Name) })
				}
				if !pl.Script {
					label := locales.RunningTurnOff()
					if off {
						label = locales.RunningTurnOn()
					}
					a.rowAction("toggle", iconPower(), label).OnClick(func() {
						a.post(func() { plugins.setEnabled(pl.Name, off) })
					})
				}
				a.rowAction("details", iconInfo(), locales.RunningDetails()).OnClick(func() {
					a.post(func() { a.host.showSettings(prefsPlugins, pluginDetailKey+pl.Name) })
				})
				a.rowAction("log", iconScrollText(), locales.RunningShowLog()).OnClick(func() {
					a.post(func() { a.showPluginLogOf(pl) })
				})
			})
		})
	})
}

// runningMenu is the menu of a row of the table: what its buttons do.
func (a *app) runningMenu(m *ui.Menu, row *runRow) {
	pl, off := row.pl, row.st.Disabled
	m.Item(locales.RunningRestart()).Disabled(!pl.HasCode() || pl.Script || off).OnClick(func() {
		go plugins.restart(pl.Name)
	})
	if !pl.Script {
		label := locales.RunningTurnOff()
		if off {
			label = locales.RunningTurnOn()
		}
		m.Item(label).OnClick(func() {
			a.post(func() { plugins.setEnabled(pl.Name, off) })
		})
	}
	m.Separator()
	m.Item(locales.RunningDetails()).OnClick(func() {
		a.post(func() { a.host.showSettings(prefsPlugins, pluginDetailKey+pl.Name) })
	})
	m.Item(locales.RunningShowLog()).OnClick(func() {
		a.post(func() { a.showPluginLogOf(pl) })
	})
}

// pluginDetailKey starts the key of showSettings that opens the details
// of a plugin, by its name after it.
const pluginDetailKey = "plugin:"

// rowAction is a small button of a row, showing an icon, its tooltip
// the label.
func (a *app) rowAction(key string, icon *ui.SVG, label string) ui.Element {
	p := a.pal
	b := ui.ButtonBase().Key(key).Style(style.Width(24), style.Height(24)).Style(style.Radius(5), style.Justify(style.Center), style.Align(style.Center), style.NoShrink(true)).
		Label(label).Tooltip(label).Style(revealFade)
	col := p.muted
	b.Style(style.Hover(style.Background(p.hover)))
	pressPose(b)
	b.Children(func() {
		ui.Icon(icon).Style(style.FontSize(13), style.TextColor(col))
	})
	return b
}

// sparkline draws the memory a plugin held at its last readings, scaled
// to the most it held, as a line over a faint fill.
func (a *app) sparkline(h *memHistory, col style.Color) {
	box := ui.Box().Key("spark").Style(style.Width(40), style.Height(14)).Style(style.NoShrink(true))
	if h == nil || h.n < 2 {
		return
	}
	box.Draw(func(pt *ui.Painter, r ui.Rect) {
		var top float32
		for _, v := range h.vals[:h.n] {
			top = max(top, v)
		}
		if top == 0 {
			pt.Fill(ui.Rect{X: r.X, Y: r.Y + r.H - 1, W: r.W, H: 1}, col.Alpha(0.25), 0)
			return
		}
		step := r.W / float32(memSamples-1)
		x0 := r.X + r.W - step*float32(h.n-1)
		for i, v := range h.vals[:h.n] {
			x := x0 + step*float32(i)
			y := r.Y + r.H - 1 - (r.H-2)*v/top
			pt.Fill(ui.Rect{X: x - step/2, Y: y, W: step, H: r.Y + r.H - y}, col.Alpha(0.12), 0)
			h.pts[i] = [2]float32{x, y}
		}
		pt.StrokePolyline(h.pts[:h.n], 1.25, col.Alpha(0.85))
	})
}

// Plugin Log

// logLevel is a level of the lines of the log, as a bit of the levels
// shown.
type logLevel uint8

const (
	logDebug logLevel = 1 << iota
	logInfo
	logWarn
	logError
	logAllLevels = logDebug | logInfo | logWarn | logError
)

// logLevels are the levels in the order the bar shows them.
var logLevels = [...]logLevel{logError, logWarn, logInfo, logDebug}

func levelOf(s string) logLevel {
	switch s {
	case "error":
		return logError
	case "warn":
		return logWarn
	case "debug":
		return logDebug
	}
	return logInfo
}

func (l logLevel) title() string {
	switch l {
	case logError:
		return locales.LogLevelError()
	case logWarn:
		return locales.LogLevelWarn()
	case logDebug:
		return locales.LogLevelDebug()
	}
	return locales.LogLevelInfo()
}

func (l logLevel) color(p *palette) style.Color {
	switch l {
	case logError:
		return p.dangerFg
	case logWarn:
		return p.modifiedFg
	case logDebug:
		return p.faint
	}
	return p.accent
}

// logRowH is the height of a line of the log.
const logRowH = 22

// logFlash is how long a line new to the log stands out as it comes.
const logFlash = 900 * time.Millisecond

// logFollow is how the log glides to a line that comes while its end
// shows.
var logFollow = ui.Animation{Duration: motionHover, Ease: ui.EaseOut}

// logView is what the Plugin Log keeps: the filters, and the numbers of
// the lines they let through, oldest first, of the lines up to upTo.
type logView struct {
	plugin string
	levels logLevel
	query  string
	shown  []uint64
	upTo   uint64
	// made is what shown was made for: the filters and the log's floor,
	// which clearing it moves.
	made   logFilter
	list   *ui.ListElement[uint64, uint64]
	scroll *ui.ScrollState
	// came are the lines that came of late, as they stand out: each batch
	// from the line it starts at, until the next. seen is how many lines
	// were shown as the end last showed, and its filters.
	came []logBatch
	seen int
}

// logBatch is lines that came in the same frame, from the line of number
// from, at.
type logBatch struct {
	from uint64
	at   time.Time
}

// logFilter is what the lines of the log shown follow.
type logFilter struct {
	plugin string
	levels logLevel
	query  string
	floor  uint64
}

// sync takes the lines that came since it last did, those the filters
// let through, and starts again as the filters change: under the lock of
// the log, which it holds as briefly as the new lines take. now is the
// frame's time, which the lines that came stand out from.
func (v *logView) sync(h *pluginHost, now time.Time) {
	h.mu.Lock()
	defer h.mu.Unlock()
	r := &h.log
	f := logFilter{v.plugin, v.levels, strings.TrimSpace(v.query), r.floor}
	fresh := v.made != (logFilter{}) || v.upTo > 0
	if f != v.made {
		// Made again: none of the lines are new to it.
		v.made, v.shown, v.upTo, v.seen, v.came = f, v.shown[:0], r.first(), math.MaxInt, v.came[:0]
		fresh = false
	}
	for len(v.came) > 0 && now.Sub(v.came[0].at) >= logFlash {
		v.came = v.came[1:]
	}
	first := r.first()
	// The lines the ring let go of, at the start.
	drop := 0
	for drop < len(v.shown) && v.shown[drop] < first {
		drop++
	}
	v.shown = v.shown[drop:]
	v.seen = max(0, v.seen-drop)
	had := len(v.shown)
	for n := max(v.upTo, first); n < r.next; n++ {
		if v.matches(r.at(n), &f) {
			v.shown = append(v.shown, n)
		}
	}
	v.upTo = r.next
	if fresh && len(v.shown) > had {
		v.came = append(v.came, logBatch{v.shown[had], now})
	}
}

// cameAt is when the line of number n came, false for one that came
// before the lines that stand out.
func (v *logView) cameAt(n uint64) (time.Time, bool) {
	for i := len(v.came) - 1; i >= 0; i-- {
		if n >= v.came[i].from {
			return v.came[i].at, true
		}
	}
	return time.Time{}, false
}

// matches reports whether the filters let a line through.
func (v *logView) matches(l *plugin.LogLine, f *logFilter) bool {
	if f.plugin != "" && l.Plugin != f.plugin {
		return false
	}
	if f.levels&levelOf(l.Level) == 0 {
		return false
	}
	return f.query == "" || containsFold(l.Message, f.query) || containsFold(l.Plugin, f.query)
}

// containsFold reports whether sub is in s, whatever their case, without
// making a copy of either.
func containsFold(s, sub string) bool {
	if len(sub) > len(s) {
		return false
	}
	for i := 0; i+len(sub) <= len(s); {
		if strings.EqualFold(s[i:i+len(sub)], sub) {
			return true
		}
		_, w := utf8.DecodeRuneInString(s[i:])
		i += w
	}
	return false
}

// line is a copy of the line of number n, false once the log let go of
// it.
func (v *logView) line(h *pluginHost, n uint64) (plugin.LogLine, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if n < h.log.first() || n >= h.log.next {
		return plugin.LogLine{}, false
	}
	return *h.log.at(n), true
}

// text is the lines shown, as the clipboard takes them.
func (v *logView) text(h *pluginHost) string {
	var b strings.Builder
	h.mu.Lock()
	defer h.mu.Unlock()
	first := h.log.first()
	for _, n := range v.shown {
		if n >= first {
			writeLogLine(&b, h.log.at(n))
		}
	}
	return b.String()
}

func writeLogLine(b *strings.Builder, l *plugin.LogLine) {
	fmt.Fprintf(b, "%s [%s] %s: %s\n", l.Time.Format("15:04:05.000"), l.Level, l.Plugin, l.Message)
}

// logViewUI mounts the controls and virtualized, keyed log stream.
func (a *app) logViewUI(v *toolView) {
	c := ui.Current()
	h, l := plugins, &v.log
	ids := ui.NewSignalFunc([]uint64(nil), slices.Equal[[]uint64])
	empty := ui.NewSignal(true)
	refresh := func() {
		l.sync(h, c.Now())
		ids.Set(slices.Clone(l.shown))
		h.mu.Lock()
		noLog := h.log.next == h.log.first()
		h.mu.Unlock()
		empty.Set(noLog)
	}
	ui.Watch(a.uiChanges, func(_, _ uint64) { refresh() })
	a.logBar(l, ids)
	ui.Show(empty, func() { a.toolEmpty("log-none", iconScrollText(), locales.PluginLogEmpty(), "", nil) })
	ui.Show(func() bool { return !empty.Get() && len(ids.Get()) == 0 }, func() {
		a.toolEmpty("log-no-match", iconSearch(), locales.LogNoMatch(), locales.LogClearFilters(), func() {
			l.plugin, l.levels, l.query = "", logAllLevels, ""
			a.changed()
		})
	})
	ui.Box().Key("log-body").Style(style.Grow(1), style.MinHeight(0)).Hidden(func() bool { return len(ids.Get()) == 0 }).Children(func() {
		list := ui.List(ids, func(n uint64) uint64 { return n }, func(n uint64, _ ui.ListRow) {
			line, ok := l.line(h, n)
			if !ok {
				return
			}
			a.logRow(l, n, line)
		}).RowHeight(logRowH).FollowEnd().FollowAnimation(logFollow).
			Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(4, 0, 8, 0)).Label(locales.PluginLogTitle())
		l.list = list
		list.Element.Key("log-lines").TrackScroll(l.scroll)
		ui.OnCleanup(func() { l.list = nil })
		atEnd := func() bool { return l.scroll.Y() >= l.scroll.MaxY()-2 }
		ui.Watch(func() int {
			if atEnd() {
				return len(ids.Get())
			}
			return -1
		}, func(n, _ int) {
			if n >= 0 {
				l.seen = n
			}
		})
		ui.Show(func() bool { return !atEnd() }, func() {
			ui.DynamicOn(func() int { return len(ids.Get()) - l.seen }, func(n int) { a.logJump(l, n) })
		})
	})
}

func (a *app) logRow(l *logView, n uint64, line plugin.LogLine) {
	p := a.pal
	lvl := levelOf(line.Level)
	mono := a.settings.FontFamily
	row := ui.Row().Style(style.Height(logRowH), style.Padding(0, 14), style.Gap(10), style.Align(style.Center))
	row.ContextMenu(func(m *ui.Menu) {
		m.Item(locales.LogCopyLine()).OnClick(func() {
			var b strings.Builder
			writeLogLine(&b, &line)
			a.services.WriteClipboard(strings.TrimSuffix(b.String(), "\n"))
		})
		m.Item(locales.LogOnlyPlugin(line.Plugin)).Disabled(l.plugin == line.Plugin).OnClick(func() {
			l.plugin = line.Plugin
			a.changed()
		})
	})
	row.Draw(func(pt *ui.Painter, r ui.Rect) {
		p := a.pal
		bg := p.editor
		if lvl == logError {
			bg = p.dangerFg.Alpha(0.07).Over(bg)
		}
		if at, ok := l.cameAt(n); ok && !pt.Preferences().ReduceMotion {
			since := pt.Now().Sub(at)
			if since < logFlash {
				k := 1 - ui.EaseOut(float32(since)/float32(logFlash))
				bg = p.accent.Alpha(0.18 * k).Over(bg)
				pt.RepaintAfter(time.Second / 30)
			}
		}
		if pt.Hovered() {
			bg = p.hover.Over(bg)
		}
		pt.Fill(r, bg, 0)
	})
	row.Children(func() {
		ui.Text(line.Time.Format("15:04:05.000")).Key("time").Style(style.Font(mono), style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true), style.NoShrink(true))
		ui.Row().Key("level").Style(style.Width(64), style.NoShrink(true), style.Gap(6), style.Align(style.Center)).Children(func() {
			ui.Box().Key("dot").Style(style.Width(6), style.Height(6), style.Radius(3), style.NoShrink(true), style.Background(lvl.color(p)))
			ui.Text(line.Level).Style(style.Font(mono), style.FontSize(11.5), style.TextColor(lvl.color(p)), style.SingleLine(true))
		})
		ui.Text(line.Plugin).Key("plugin").Style(style.FontSize(12), style.TextColor(p.muted), style.SingleLine(true), style.Width(120), style.NoShrink(true))
		msg, _, multi := strings.Cut(line.Message, "\n")
		if multi {
			msg += " …"
		}
		t := ui.Text(msg).Key("msg").Style(style.Font(mono), style.FontSize(12), style.TextColor(p.text),
			style.SingleLine(true), style.Grow(1), style.Shrink(1), style.MinWidth(0))
		if multi || len(msg) > 120 {
			t.Tooltip(line.Message)
		}
	})
}

// logBar holds the live filters and actions for a log.
func (a *app) logBar(l *logView, rows *ui.Signal[[]uint64]) {
	c := ui.Current()
	p := a.pal
	query := ui.NewSignal(l.query)
	copied := ui.NewSignal(false)
	var cancel func()
	ui.OnCleanup(func() {
		if cancel != nil {
			cancel()
		}
	})
	ui.Watch(query.Get, func(text, _ string) {
		if text != l.query {
			l.query = text
			a.changed()
		}
	})
	ui.Watch(a.uiChanges, func(_, _ uint64) { query.Set(l.query) })
	a.toolBar(func() {
		label := func() string {
			a.uiChanges()
			if l.plugin == "" {
				return locales.LogAllPlugins()
			}
			if pl := plugins.reg.Plugin(l.plugin); pl != nil {
				return pl.Title()
			}
			return l.plugin
		}
		pick := ui.ButtonBase().Key("plugin").Style(style.Height(26), style.Padding(0, 8, 0, 9), style.Gap(6), style.Radius(6), style.Align(style.Center),
			style.NoShrink(true), style.Background(p.surface), style.BorderWidth(1), style.BorderColor(p.border), hoverFade,
			style.Hover(style.Background(p.surfaceHover))).Label(label)
		pick.Children(func() {
			ui.Icon(iconPlug()).Style(style.FontSize(12), style.TextColor(p.muted))
			ui.Text(label).Key("label").Style(style.FontSize(12), style.TextColor(p.text), style.SingleLine(true), style.MaxWidth(160))
			ui.Icon(iconChevronDown()).Style(style.FontSize(11), style.TextColor(p.muted))
		})
		pick.Menu(func(m *ui.Menu) {
			apply := func(name string) { l.plugin = name; a.changed() }
			m.Item(locales.LogAllPlugins()).Checked(l.plugin == "").OnClick(func() { apply("") })
			m.Separator()
			for _, pl := range plugins.reg.Plugins() {
				m.Item(pl.Title()).Checked(l.plugin == pl.Name).OnClick(func() { apply(pl.Name) })
			}
		})
		ui.Row().Key("levels").Style(style.Height(26), style.Padding(2), style.Gap(2), style.Radius(7), style.Background(p.text.Alpha(0.05)), style.NoShrink(true), style.Align(style.Center)).Children(func() {
			for _, lvl := range logLevels {
				on := func() bool { a.uiChanges(); return l.levels&lvl != 0 }
				b := ui.ButtonBase().Key(lvl).Style(style.Height(22), style.Padding(0, 8), style.Gap(5), style.Radius(5), style.Align(style.Center), hoverFade,
					style.When(on, style.Background(p.editor), style.Shadow(style.BoxShadow{Y: 1, Blur: 2, Color: p.shadow.Alpha(0.5)})),
					style.Hover(style.Background(p.hover))).Label(lvl.title()).Checked(on).
					OnClick(func() { l.levels ^= lvl; a.changed() })
				pressPose(b)
				b.Children(func() {
					ui.Box().Key("dot").Style(style.Width(6), style.Height(6), style.Radius(3), hoverFade,
						style.Background(func() style.Color {
							if on() {
								return lvl.color(p)
							}
							return p.faint.Alpha(0.6)
						}))
					ui.Text(lvl.title()).Key("t").Style(style.FontSize(11.5), style.SingleLine(true), hoverFade,
						style.TextColor(func() style.Color {
							if on() {
								return p.text
							}
							return p.faint
						}))
				})
			}
		})
		search := ui.SearchField(query).Label(locales.LogFilter())
		a.textKeys(search).Key("query").Style(style.Grow(1), style.Shrink(1), style.MinWidth(80), style.MaxWidth(320), style.FontSize(12))
		ui.Spacer()
		ui.Text(func() string { return locales.LogLines(len(rows.Get())) }).Key("count").
			Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(p.faint), style.SingleLine(true), style.NoShrink(true)).
			ContentTransition(ui.ContentTransition{Numeric: true})
		ui.DynamicOn(copied.Get, func(on bool) {
			icon, label := iconCopy(), locales.LogCopy()
			if on {
				icon, label = iconCheck(), locales.LogCopied()
			}
			a.toolButton("copy", icon, label).Disabled(func() bool { return len(rows.Get()) == 0 }).OnClick(func() {
				a.services.WriteClipboard(l.text(plugins))
				copied.Set(true)
				if cancel != nil {
					cancel()
				}
				cancel = c.After(caretIdle, func() { copied.Set(false); cancel = nil })
			})
		})
		a.toolButton("clear", iconTrash(), locales.LogClear()).OnClick(func() {
			plugins.mu.Lock()
			plugins.log.clear()
			plugins.mu.Unlock()
			l.seen = 0
			for _, other := range plugins.apps() {
				other.invalidate()
			}
		})
	})
}

// logJump is the pill over the end of the log while it is scrolled up
// from it: a click goes back to the end, which it follows again. It
// tells how many lines came since.
func (a *app) logJump(l *logView, fresh int) {
	p := a.pal
	label := locales.LogJump()
	if fresh > 0 {
		label = locales.LogNewLines(fresh)
	}
	ui.Row().Key("log-jump").Style(style.Position(style.Absolute), style.Left(0), style.Right(0), style.Bottom(14), style.Justify(style.Center)).PassThrough(true).Style(popUpPill).Children(func() {
		b := ui.ButtonBase().Key("pill").Style(style.Height(28), style.Padding(0, 12, 0, 10), style.Gap(6), style.Radius(14), style.Align(style.Center), style.Background(p.fill), style.Shadow(style.BoxShadow{X: 0, Y: 4, Blur: 14, Spread: 0, Color: p.shadow})).Label(locales.LogJump()).Tooltip(locales.LogJump())
		b.Style(style.Pressed(style.Background(p.fillPressed)), style.Hover(style.Background(p.fillHover)))
		b.Style(hoverFade)
		pressPose(b)
		b.Children(func() {
			ui.Icon(iconArrowDown()).Style(style.FontSize(13), style.TextColor(p.fillText))
			ui.Text(label).Key("label").Style(style.FontSize(12), style.FontWeight(500), style.FontFeatures("tnum"), style.TextColor(p.fillText), style.SingleLine(true)).
				ContentTransition(ui.ContentTransition{Numeric: true})
		})
		b.OnClick(func() {
			l.list.ScrollToEnd()
		})
	})
}

// popUpPill is how the pill over the end of the log comes and goes: up a
// little as it fades in, and down as it fades out.
var popUpPill = style.Of(ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Colors: true}), style.Enter(style.Y(8), style.Opacity(0)), style.Exit(style.Y(8), style.Opacity(0)))
