package main

import (
	"fmt"
	"os"
	"slices"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/keymap"
	"lidelle/internal/settings"
	"lidelle/locales"
)

// keysPane is the keyboard shortcuts of the settings window: every
// command with its keys, which a person changes by pressing new ones.
type keysPane struct {
	w     *prefsWindow
	query string
	// byKeys has the search find the commands of the keys pressed in it,
	// found, rather than those of the text typed.
	byKeys bool
	found  []keymap.Stroke
	// recording is the command whose keys are being pressed, nil for none,
	// and strokes what was pressed of them: two for a chord.
	recording *command
	strokes   []keymap.Stroke
	// filter is which commands show, and lists the place of the list of
	// each; chosen is the command chosen in them, by its ID.
	filter keyFilter
	lists  [keyFilters]*ui.ScrollState
	chosen string
	// searchH, keysH and listH are the search by text, the search by keys
	// and the list, which the keyboard moves between.
	searchH, keysH, listH ui.Element
	searchInput           *ui.TextInputElement
	queryValue            *ui.Signal[string]
	selected              *ui.Signal[string]
	filterValue           *ui.Signal[int]
	searchFocus           bool
	selectQuery           bool
	listFocus             bool
}

// keyFilter is which commands the shortcuts show: all of them, those
// whose keys the person changed, or those whose keys another command has
// too.
type keyFilter int

const (
	keysAll keyFilter = iota
	keysChanged
	keysConflicting
	keyFilters
)

// shows reports whether the filter shows the row.
func (f keyFilter) shows(r keyRow) bool {
	switch f {
	case keysChanged:
		return r.changed()
	case keysConflicting:
		return len(r.others) > 0
	}
	return true
}

// keyGroups are the menus whose commands the shortcuts group, in the
// order of the menu bar, by the prefixes of their commands' IDs.
var keyGroups = []struct {
	label    func() string
	prefixes []string
}{
	{locales.MenuFile, []string{"file.", "remote."}},
	{locales.MenuEdit, []string{"edit.", "markdown."}},
	{locales.MenuSelection, []string{"sel."}},
	{locales.MenuView, []string{"view.", "editor.", "image.", "mermaid.", "explorer."}},
	{locales.MenuGo, []string{"go."}},
	{locales.MenuGit, []string{"git.", "review."}},
	{locales.MenuPlugins, []string{"plugins.", "script."}},
	{locales.MenuAccount, []string{"account."}},
	{locales.MenuHelp, []string{"help."}},
}

const pluginsKeyGroup = 6

// keyGroup is the group of the command of id, of keyGroups: the last for
// one of no menu.
func keyGroup(id string) int {
	for i, g := range keyGroups {
		if slices.ContainsFunc(g.prefixes, func(p string) bool { return strings.HasPrefix(id, p) }) {
			return i
		}
	}
	if plugins != nil && plugins.reg.CommandPlugin(id) != nil {
		return pluginsKeyGroup
	}
	return len(keyGroups) - 1
}

// keyItem is a line of the list of the shortcuts: the head of a group,
// with how many of its commands show, or a command.
type keyItem struct {
	head  string
	count int
	row   keyRow
}

// key is the identity of the line in the list.
func (it keyItem) key() string {
	if it.head != "" {
		return "head:" + it.head
	}
	return it.row.cmd.id
}

// keyItems are the rows under the heads of their groups, in the order of
// the menus.
func keyItems(rows []keyRow) []keyItem {
	byGroup := make([][]keyRow, len(keyGroups))
	for _, r := range rows {
		g := keyGroup(r.cmd.id)
		byGroup[g] = append(byGroup[g], r)
	}
	var out []keyItem
	for g, rs := range byGroup {
		if len(rs) == 0 {
			continue
		}
		out = append(out, keyItem{head: keyGroups[g].label(), count: len(rs)})
		for _, r := range rs {
			out = append(out, keyItem{row: r})
		}
	}
	return out
}

// keySource is where the keys of a command come from.
type keySource int

const (
	keyNone keySource = iota
	keyDefault
	keyUser
	keyRemoved
)

// keyRow is a command as the shortcuts show it: its keys, where they come
// from, and how many bindings of the file it has with a condition or
// arguments besides.
type keyRow struct {
	cmd    command
	keys   []keymap.Stroke
	source keySource
	more   int
	// others are the labels of the other commands with the same keys.
	others []string
}

// changed reports whether the person changed the row's keys.
func (r keyRow) changed() bool { return r.source == keyUser || r.source == keyRemoved }

func equalKeyRow(a, b keyRow) bool {
	return a.cmd.id == b.cmd.id && a.cmd.label == b.cmd.label && a.cmd.accel == b.cmd.accel &&
		a.source == b.source && a.more == b.more && slices.Equal(a.keys, b.keys) && slices.Equal(a.others, b.others)
}

// defaultAccel is a command's own shortcut, of its menu or of the view.
func defaultAccel(cmd command) string {
	if cmd.accel != "" {
		return cmd.accel
	}
	return platformAccel(cmd.id, viewKeys[cmd.id])
}

// rows are the commands of a's window with their keys.
func (k *keysPane) rows(a *app) []keyRow {
	km := k.w.m.keys
	var rows []keyRow
	for _, cmd := range a.listedCommands() {
		names := commandNames(cmd.id)
		r := keyRow{cmd: cmd}
		if keys := km.Last(names...); keys != nil {
			r.keys, r.source = keys, keyUser
		} else if st, ok := parseAccel(defaultAccel(cmd)); ok {
			r.keys, r.source = []keymap.Stroke{st}, keyDefault
			if km.Removes(names...) {
				r.keys, r.source = nil, keyRemoved
			}
		} else if keys := chordKeys(cmd.id); keys != nil {
			r.keys, r.source = keys, keyDefault
			if km.Removes(names...) {
				r.keys, r.source = nil, keyRemoved
			}
		}
		if km != nil {
			for _, b := range km.Bindings {
				if !b.Removal() && (b.When != nil || len(b.Args) > 0) && slices.Contains(names, b.Command) {
					r.more++
				}
			}
		}
		rows = append(rows, r)
	}
	// The commands that share their keys.
	byKeys := map[string][]int{}
	for i, r := range rows {
		if len(r.keys) > 0 {
			ks := keymap.KeysString(r.keys)
			byKeys[ks] = append(byKeys[ks], i)
		}
	}
	for _, same := range byKeys {
		if len(same) < 2 {
			continue
		}
		for _, i := range same {
			for _, j := range same {
				overload := rows[i].source == keyDefault && rows[j].source == keyDefault &&
					sharedEditorShortcut(rows[i].cmd.id, rows[j].cmd.id)
				if i != j && !overload {
					rows[i].others = append(rows[i].others, rows[j].cmd.label)
				}
			}
		}
	}
	return rows
}

// Command-Enter inserts a line in source editors and toggles a task in
// Markdown prose. Both contexts keep their command in Settings.
func sharedEditorShortcut(a, b string) bool {
	return a == "sel.lineBelow" && b == "markdown.toggleTask" || b == "sel.lineBelow" && a == "markdown.toggleTask"
}

// match reports whether the search finds the row.
func (k *keysPane) match(r keyRow) bool {
	if k.byKeys {
		return len(k.found) == 0 || len(r.keys) >= len(k.found) && slices.Equal(r.keys[:len(k.found)], k.found)
	}
	text := strings.ToLower(r.cmd.label + " " + r.cmd.id + " " + keymap.KeysString(r.keys))
	for _, word := range strings.Fields(strings.ToLower(k.query)) {
		if !strings.Contains(text, word) {
			return false
		}
	}
	return true
}

func (k *keysPane) view() {
	w := k.w
	if len(w.m.wins) == 0 {
		return
	}
	a := w.m.wins[0].a
	k.selected = ui.NewSignal(k.chosen)
	k.filterValue = ui.NewSignal(int(k.filter))
	ui.Watch(k.selected.Get, func(id, _ string) { k.chosen = id })
	ui.Watch(k.filterValue.Get, func(value, _ int) {
		if f := keyFilter(value); f != k.filter {
			k.filter = f
			w.changed()
		}
	})
	ui.Watch(w.changes, func(_, _ uint64) {
		if value := int(k.filter); k.filterValue.Peek() != value {
			k.filterValue.Set(value)
		}
		if id := k.chosen; k.selected.Peek() != id {
			k.selected.Set(id)
		}
	})
	all := ui.NewMemoFunc(func() []keyRow {
		w.changes()
		return slices.DeleteFunc(k.rows(a), func(row keyRow) bool { return !k.match(row) })
	}, func(a, b []keyRow) bool { return slices.EqualFunc(a, b, equalKeyRow) })
	counts := ui.NewMemo(func() [keyFilters]int {
		var counts [keyFilters]int
		for _, row := range all.Get() {
			for f := range keyFilters {
				if f.shows(row) {
					counts[f]++
				}
			}
		}
		return counts
	})
	w.head("keys-head", iconKeyboard(), prefSection(prefsShortcuts), k.searchBar)
	k.filterChips(counts.Get)
	ui.Column().Style(style.Grow(1), style.MinHeight(0)).Children(func() {
		ui.DynamicOn(k.filterValue.Get, func(choice int) {
			filter := keyFilter(choice)
			items := ui.NewMemoFunc(func() []keyItem {
				var rows []keyRow
				for _, row := range all.Get() {
					if filter.shows(row) {
						rows = append(rows, row)
					}
				}
				return keyItems(rows)
			}, nil)
			fadePage(ui.Column().Key(fmt.Sprintf("keys-page-%d", filter)).Style(style.Grow(1), style.MinHeight(0))).Children(func() {
				ui.Show(func() bool { return len(items.Get()) != 0 }, func() { k.list(items.Get, filter) }, func() {
					ui.Dynamic(func() {
						w.changes()
						text := locales.KeysNoneFound()
						if filter == keysConflicting && k.query == "" && !k.byKeys {
							text = locales.KeysNoConflicts()
						}
						var clear func()
						if k.query != "" || len(k.found) > 0 {
							clear = func() { k.clearSearch(); w.find(); w.changed() }
						}
						w.noneFound(text, clear)
					})
				})
			})
		})
	})
}

func (k *keysPane) clearSearch() {
	k.query, k.found = "", nil
	if k.queryValue != nil {
		k.queryValue.Set("")
	}
}

func (k *keysPane) focusSearch() {
	if !k.byKeys && k.searchInput != nil {
		k.searchH.Focus(ui.FocusOptions{PreventScroll: true})
		k.searchInput.SetTextSelection(0, len([]rune(k.query)))
		return
	}
	k.byKeys, k.found = false, nil
	k.searchFocus, k.selectQuery = true, true
	k.w.changed()
}

// searchBar is the search of the shortcuts, by text or by the keys pressed.
func (k *keysPane) searchBar() {
	w := k.w
	byKeys := func() bool { w.changes(); return k.byKeys }
	ui.Show(byKeys, k.keysSearch, func() {
		value := w.bindPrefText(&k.query)
		in := ui.SearchField(value).Placeholder(locales.KeysSearch())
		k.searchInput, k.queryValue = in, value
		in.Key("keys-search").Ref(&k.searchH).Label(locales.KeysSearch()).Style(style.Width(260)).
			OnShortcut(0, ui.KeyDown, func() { k.listH.Focus(ui.FocusOptions{PreventScroll: true}) })
		if k.searchFocus {
			in.AutoFocus(ui.FocusOptions{PreventScroll: true})
			k.searchFocus = false
		}
		if k.selectQuery {
			in.SetTextSelection(0, len([]rune(k.query)))
			k.selectQuery = false
		}
		ui.OnCleanup(func() {
			if k.searchInput == in {
				k.searchInput, k.queryValue = nil, nil
			}
		})
	})
	p := w.pal
	by := ui.ButtonBase().Key("keys-by-keys").Style(style.Width(28), style.Height(28), style.Radius(6), style.NoShrink(true),
		style.Align(style.Center), style.Justify(style.Center), style.Hover(style.Background(p.hover)), hoverFade,
		style.Background(func() style.Color {
			if byKeys() {
				return p.accent.Alpha(0.16)
			}
			return style.Transparent
		})).
		Label(locales.KeysSearchByKeys()).Tooltip(locales.KeysSearchByKeys()).Selected(byKeys)
	pressPose(by)
	by.Children(func() {
		ui.Icon(iconKeyboard()).Style(style.FontSize(14), style.TextColor(func() style.Color {
			if byKeys() {
				return p.accent
			}
			return p.muted
		}))
	})
	by.OnClick(func() { k.byKeys, k.found, k.searchFocus = !k.byKeys, nil, true; w.changed() })
}

// filterChip identifies the face that moves between the filters.
type filterChip struct{}

func (k *keysPane) filterChips(counts func() [keyFilters]int) {
	p := k.w.pal
	labels := [keyFilters]string{locales.KeysFilterAll(), locales.KeysFilterChanged(), locales.KeysFilterConflicts()}
	ui.Row().Key("keys-filters").Style(style.Padding(10, 24), style.Gap(8), style.Align(style.Center),
		style.NoShrink(true), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(func() {
		chips := ui.SegmentedBase(k.filterValue)
		chips.Group.Key("chips").Style(style.Gap(6)).Label(locales.KeysFilter()).Children(func() {
			for f := range keyFilters {
				chosen := func() bool { return k.filterValue.Get() == int(f) }
				hovered := ui.NewSignal(false)
				chip := chips.Segment().Style(style.Direction(style.Horizontal), style.Height(26), style.Padding(0, 6, 0, 11),
					style.Gap(7), style.Radius(13), style.Align(style.Center), style.Hover(style.Background(p.hover)), hoverFade).
					Label(labels[f]).FocusRing(false)
				chip.OnHover(func(on bool) { hovered.Set(on) })
				pressPose(chip)
				chip.Children(func() {
					ui.Show(chosen, func() {
						ui.Box().Key("face").Style(style.Position(style.Absolute), style.Left(0), style.Top(0), style.Right(0), style.Bottom(0),
							style.Radius(13), style.Background(p.accent.Alpha(0.10)), style.BorderWidth(1), style.BorderColor(p.accent.Alpha(0.45)),
							style.Shadow(func() style.BoxShadow {
								if chip.FocusVisible() {
									return style.BoxShadow{Spread: 3, Color: p.accent.Alpha(0.25)}
								}
								return style.BoxShadow{}
							}),
							ui.Animate(&ui.Transition{Animation: motionAnimation(motionMove), Match: filterChip{}})).PassThrough(true)
					})
					col := func() style.Color {
						if chosen() || hovered.Get() {
							return p.text
						}
						return p.muted
					}
					if f == keysConflicting {
						ui.Icon(iconTriangleAlert()).Style(style.FontSize(11.5), style.TextColor(col), style.NoShrink(true))
					}
					ui.Text(labels[f]).Style(style.FontSize(12), style.FontWeight(500), style.TextColor(col), style.SingleLine(true))
					ui.Text(func() string { return fmt.Sprint(counts()[f]) }).Key("count").Style(style.FontSize(10.5), style.FontWeight(600),
						style.FontFeatures("tnum"), style.Padding(0, 6), style.Radius(8), style.MinWidth(18), style.TextAlign(style.Center),
						style.Dynamic(func() style.Attr {
							fg, bg := p.faint, p.text.Alpha(0.07)
							if chosen() {
								fg, bg = p.accent, p.accent.Alpha(0.16)
							}
							if f == keysConflicting && counts()[f] > 0 {
								fg, bg = p.modifiedFg, p.modified.Alpha(0.16)
							}
							return style.Of(style.TextColor(fg), style.Background(bg))
						}), hoverFade).ContentTransition(ui.ContentTransition{Numeric: true})
				})
			}
		})
	})
}

// list retains the command selection by ID and leaves each filter's
// scroll position in its own ScrollState.
func (k *keysPane) list(items func() []keyItem, filter keyFilter) {
	w := k.w
	if k.lists[filter] == nil {
		k.lists[filter] = ui.NewScrollState()
	}
	list := ui.List(items, func(it keyItem) string { return it.key() }, func(item keyItem, row ui.ListRow) {
		if item.head != "" {
			k.groupHead(item)
			return
		}
		k.row(item.row, row.Selected, k.listH.FocusWithin)
	}).Header(func(it keyItem) bool { return it.head != "" }).RowLabel(func(it keyItem) string { return it.row.cmd.label }).
		Select(k.selected).OnActivate(func(it keyItem) {
		if it.head == "" {
			k.record(it.row.cmd)
		}
	}).
		Style(style.Grow(1), style.Padding(0, 12, 16, 12)).SelectionColor(style.Transparent)
	list.Key("keys-list").Ref(&k.listH).Label(prefSection(prefsShortcuts)).FocusRing(false).TrackScroll(k.lists[filter])
	if k.listFocus {
		list.AutoFocus(ui.FocusOptions{PreventScroll: true})
		k.listFocus = false
	}
	chosen := func() (keyRow, bool) {
		for _, item := range items() {
			if item.head == "" && item.row.cmd.id == k.selected.Peek() {
				return item.row, true
			}
		}
		return keyRow{}, false
	}
	for _, key := range []ui.Key{ui.KeyBackspace, ui.KeyDelete} {
		k.listH.OnShortcut(0, key, func() {
			if r, ok := chosen(); ok && len(r.keys) > 0 {
				k.removeKeys(r.cmd)
			}
		})
	}
	k.listH.OnShortcut(0, ui.KeyLeft, func() { w.sectionsH.Focus(ui.FocusOptions{PreventScroll: true}) })
	k.listH.OnShortcut(0, ui.KeyEscape, func() {
		if k.query != "" || len(k.found) > 0 || k.filter != keysAll {
			k.clearSearch()
			k.listFocus = k.filter != keysAll
			k.filter = keysAll
			w.changed()
		}
	})
}

// groupHead is the head of a menu's commands in the list, with how many
// show: opaque, as the commands scroll under it.
func (k *keysPane) groupHead(it keyItem) {
	p := k.w.pal
	ui.Row().Key("head").Style(style.Height(34), style.Padding(10, 12, 0, 12), style.Gap(8), style.Align(style.Center), style.Background(p.editor)).Children(func() {
		ui.Text(strings.ToUpper(it.head)).Style(style.FontSize(10.5), style.FontWeight(600), style.LetterSpacing(0.7), style.TextColor(p.faint), style.SingleLine(true))
		ui.Text(fmt.Sprint(it.count)).Key("count").Style(style.FontSize(10.5), style.FontFeatures("tnum"), style.TextColor(p.faint.Alpha(0.7)), style.SingleLine(true)).
			ContentTransition(ui.ContentTransition{Numeric: true})
		ui.Box().Style(style.Height(1), style.Grow(1), style.Background(p.border))
	})
}

// The widths of the columns of the shortcuts after the command's.
const (
	keysWidth    = 168
	sourceWidth  = 84
	actionsWidth = 84
)

// keyMark is the identity of the mark under the command chosen, which
// slides from row to row as the keys move the choice.
type keyMark struct{}

// keysSearch is the search by keys: what is pressed in it finds the
// commands whose keys start so.
func (k *keysPane) keysSearch() {
	p := k.w.pal
	box := ui.ButtonBase().Key("keys-search-keys").Style(style.Width(260), style.Height(28), style.Padding(0, 10), style.Gap(6),
		style.Radius(6), style.Align(style.Center), style.Background(p.surface), style.BorderColor(p.accent), style.BorderWidth(1),
		popIn).Label(locales.KeysPressToSearch()).Ref(&k.keysH)
	if k.searchFocus {
		box.AutoFocus(ui.FocusOptions{PreventScroll: true})
		k.searchFocus = false
	}
	box.OnKey(func(ev ui.KeyEvent) bool {
		switch {
		case ev.Key == ui.KeyTab && ev.Mods&^ui.Shift == 0:
			return false
		case ev.Key == ui.KeyEscape && ev.Mods == 0:
			k.byKeys, k.found, k.searchFocus = false, nil, true
		case ev.Key == ui.KeyBackspace && ev.Mods == 0:
			k.found = nil
		case keymap.KnownKey(ev.Key):
			k.found = []keymap.Stroke{{Mods: ev.Mods, Key: ev.Key}}
		}
		k.w.changed()
		return true
	})
	box.Children(func() {
		ui.Icon(iconKeyboard()).Style(style.FontSize(13), style.TextColor(p.accent), style.NoShrink(true))
		ui.Dynamic(func() {
			k.w.changes()
			if len(k.found) == 0 {
				ui.Text(locales.KeysPressToSearch()).Style(style.FontSize(12), style.TextColor(p.faint), style.SingleLine(true))
				return
			}
			k.caps(k.found, false, false)
		})
	})
}

// caps shows keys as caps, a cap for each key, the strokes of a chord
// apart: large ones for the dialog that takes them, which pop in as they
// are pressed.
func (k *keysPane) caps(keys []keymap.Stroke, large, conflict bool) {
	p := k.w.pal
	edge := p.border
	if conflict {
		edge = p.modifiedFg.Alpha(0.6)
	}
	size, h, minW, gap := float32(11), float32(20), float32(20), float32(3)
	if large {
		size, h, minW, gap = 15, 32, 32, 5
	}
	ui.Row().Style(style.Gap(gap*3), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		for i, st := range keys {
			ui.Row().Key(i).Style(style.Gap(gap), style.Align(style.Center)).Children(func() {
				for j, cap := range accelCaps(st.Accel(), macKeys()) {
					b := ui.Row().Key(j).Style(style.MinWidth(minW), style.Height(h), style.Padding(0, size/2.5), style.Radius(h/5), style.Align(style.Center), style.Justify(style.Center), style.Background(p.surface), style.BorderColor(edge), style.BorderWidth(1, 1, 2, 1))
					if large {
						b.Style(dotPop)
					}
					b.Children(func() {
						ui.Text(cap).Style(style.FontSize(size), style.FontWeight(500), style.TextColor(p.text), style.SingleLine(true))
					})
				}
			})
		}
	})
}

// row is a command with its keys, and the buttons that change them:
// they show as the pointer is over it or it is chosen. The command chosen
// sits on a mark, which rings it while the list has the keyboard.
func (k *keysPane) row(r keyRow, chosen, focused func() bool) {
	p := k.w.pal
	row := ui.Row().Key("keys-row-"+r.cmd.id).Style(style.Padding(7, 12), style.Gap(12), style.Radius(7), style.Align(style.Center))
	hovered := ui.NewSignal(false)
	row.OnHover(func(on bool) { hovered.Set(on) }).Style(style.Hover(style.Background(p.hover)), hoverFade)
	row.Children(func() {
		ui.Show(chosen, func() {
			ui.Box().Key("mark").Style(style.Position(style.Absolute), style.Left(0), style.Top(0), style.Right(0), style.Bottom(0),
				style.Radius(7), style.BorderWidth(1), style.Dynamic(func() style.Attr {
					if focused() {
						return style.Of(style.Background(p.accent.Alpha(0.12)), style.BorderColor(p.accent.Alpha(0.55)))
					}
					return style.Of(style.Background(p.active), style.BorderColor(style.Transparent))
				}), ui.Animate(&ui.Transition{Animation: motionAnimation(motionHover), Colors: true, Match: keyMark{}})).PassThrough(true)
		})
		ui.Column().Style(style.Gap(2), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
			ui.Text(r.cmd.label).Style(style.FontSize(12.5), style.TextColor(p.text), style.SingleLine(true))
			ui.Text(r.cmd.id).Style(style.Font(k.w.monoFont()), style.FontSize(10.5), style.TextColor(p.faint), style.SingleLine(true))
		})
		ui.Row().Style(style.Width(keysWidth), style.NoShrink(true), style.Gap(6), style.Align(style.Center)).Children(func() {
			if len(r.keys) > 0 {
				k.caps(r.keys, false, len(r.others) > 0)
			} else {
				ui.Text("—").Style(style.FontSize(12), style.TextColor(p.faint))
			}
			if len(r.others) > 0 {
				tip := locales.KeysConflict(strings.Join(r.others, ", "))
				ui.Icon(iconTriangleAlert()).Key("conflict").Style(style.FontSize(12), style.TextColor(p.modifiedFg), style.NoShrink(true)).
					Label(tip).Tooltip(tip).Style(dotPop)
			}
			if r.more > 0 {
				ui.Text(locales.KeysMore(r.more)).Style(style.FontSize(10.5), style.TextColor(p.faint), style.SingleLine(true)).
					Tooltip(locales.KeysMoreTip())
			}
		})
		ui.Row().Style(style.Width(sourceWidth), style.NoShrink(true)).Children(func() {
			switch r.source {
			case keyDefault:
				ui.Text(locales.KeysDefault()).Style(style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true))
			case keyUser:
				k.pill(locales.KeysUser(), p.accent)
			case keyRemoved:
				k.pill(locales.KeysRemoved(), p.modifiedFg)
			}
		})
		ui.Row().Style(style.Width(actionsWidth), style.NoShrink(true), style.Gap(2), style.Justify(style.End)).Children(func() {
			ui.Show(func() bool { return hovered.Get() || chosen() }, func() {
				k.action("change:"+r.cmd.id, iconPencil(), locales.KeysChange(), true, func() { k.record(r.cmd) })
				k.action("remove:"+r.cmd.id, iconMinus(), locales.KeysRemove(), len(r.keys) > 0, func() { k.removeKeys(r.cmd) })
				k.action("reset:"+r.cmd.id, iconUndo(), locales.KeysReset(), r.changed(), func() { k.resetKeys(r.cmd) })
			})
		})
	})
}

// pill is where the keys of a row come from, when they are the person's,
// in col.
func (k *keysPane) pill(text string, col style.Color) {
	ui.Text(text).Key("pill").Style(style.FontSize(10.5), style.FontWeight(600), style.TextColor(col), style.Padding(1, 7), style.Radius(9), style.Background(col.Alpha(0.14)), style.SingleLine(true)).Style(dotPop)
}

// action is a button of a row of the shortcuts.
func (k *keysPane) action(key string, icon *ui.SVG, label string, on bool, fn func()) {
	p := k.w.pal
	b := ui.ButtonBase().Key("keys-"+key).Style(style.Width(24), style.Height(24)).Style(style.Radius(5), style.Align(style.Center), style.Justify(style.Center)).
		Label(label).Tooltip(label).Disabled(!on)
	if on {
		b.Style(style.Hover(style.Background(p.surfaceHover)))
	}
	b.Style(revealFade)
	pressPose(b)
	b.Children(func() {
		col := p.muted
		if !on {
			col = p.faint.Alpha(0.5)
		}
		ui.Icon(icon).Style(style.FontSize(12.5), style.TextColor(col))
	})
	b.OnClick(fn)
}

// record starts taking the keys pressed as the new keys of cmd.
func (k *keysPane) record(cmd command) {
	k.recording, k.strokes = &cmd, nil
	k.w.invalidate()
}

// stroke takes a key pressed for the command recording: a third starts
// the keys again.
func (k *keysPane) stroke(s keymap.Stroke) {
	if len(k.strokes) >= 2 {
		k.strokes = nil
	}
	k.strokes = append(k.strokes, s)
	k.w.invalidate()
}

// recordAccel takes the shortcut of command id of the menus as a key
// pressed while the keys are recorded, as the menus of macOS take their
// shortcuts before the window: it reports whether it took it.
func (k *keysPane) recordAccel(id string) bool {
	if k.recording == nil || len(k.w.m.wins) == 0 {
		return false
	}
	for _, cmd := range k.w.m.wins[0].a.commands() {
		if cmd.id == id {
			if st, ok := parseAccel(k.w.m.wins[0].a.nativeMenuAccel(cmd)); ok {
				k.stroke(st)
				return true
			}
		}
	}
	return false
}

// conflicts are the other commands whose keys are those pressed.
func (k *keysPane) conflicts() []string {
	if k.recording == nil || len(k.strokes) == 0 || len(k.w.m.wins) == 0 {
		return nil
	}
	var out []string
	for _, r := range k.rows(k.w.m.wins[0].a) {
		if r.cmd.id != k.recording.id && slices.Equal(r.keys, k.strokes) {
			if st, ok := parseAccel(defaultAccel(*k.recording)); ok && len(k.strokes) == 1 && st == k.strokes[0] &&
				r.source == keyDefault && sharedEditorShortcut(r.cmd.id, k.recording.id) {
				continue
			}
			out = append(out, r.cmd.label)
		}
	}
	return out
}

// recordView is the dialog that takes the keys pressed for a command. It
// fades in, growing a little to its size, as it shows.
func (k *keysPane) recordView() {
	ui.DynamicOn(func() *command {
		k.w.changes()
		return k.recording
	}, func(cmd *command) {
		if cmd != nil {
			k.recordDialog(*cmd)
		}
	})
}

func (k *keysPane) recordDialog(cmd command) {
	w := k.w
	p := w.pal
	c := ui.Current()
	done := func(save bool) {
		if save && len(k.strokes) > 0 {
			k.setKeys(cmd, k.strokes)
		}
		k.recording, k.strokes = nil, nil
		k.chosen = cmd.id
		w.changed()
		c.Post(func() { k.listH.Focus(ui.FocusOptions{PreventScroll: true}) })
	}
	strokes := ui.NewMemoFunc(func() []keymap.Stroke {
		w.changes()
		return slices.Clone(k.strokes)
	}, slices.Equal)
	others := ui.NewMemoFunc(func() []string {
		w.changes()
		return k.conflicts()
	}, slices.Equal)
	ui.Overlay(func() {
		back := ui.Column().Key("keys-record-back").Style(style.Position(style.Absolute), style.Left(0), style.Right(0),
			style.Top(0), style.Bottom(0), style.Align(style.Center), style.Justify(style.Center),
			style.Background(style.RGBA(0, 0, 0, 0.28)), style.Enter(style.Opacity(0)),
			ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow)})).Modal()
		back.Children(func() {
			shadow := style.BoxShadow{Y: 12, Blur: 32, Color: style.RGBA(20, 20, 40, 0.16)}
			if p.dark {
				shadow = style.BoxShadow{Y: 16, Blur: 40, Color: style.RGBA(0, 0, 0, 0.40)}
			}
			box := ui.Column().Key("keys-record").Style(style.Width(440), style.MaxWidth(style.Percent(92)), style.Padding(22),
				style.Gap(16), style.Radius(12), style.Background(style.Palette.Surface), style.BorderWidth(1),
				style.BorderColor(p.border), style.Shadow(shadow), style.Enter(style.Scale(0.96), style.Opacity(0)),
				ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Pose: true})).
				Role(ui.RoleDialog).Label(locales.KeysRecordTitle(cmd.label)).Focusable().
				AutoFocus(ui.FocusOptions{PreventScroll: true}).FocusRing(false)
			box.OnKey(func(ev ui.KeyEvent) bool {
				switch {
				case ev.Key == ui.KeyEscape && ev.Mods == 0:
					done(false)
				case ev.Key == ui.KeyEnter && ev.Mods == 0:
					done(true)
				case ev.Key == ui.KeyBackspace && ev.Mods == 0:
					k.strokes = nil
					w.changed()
				case keymap.KnownKey(ev.Key):
					k.stroke(keymap.Stroke{Mods: ev.Mods, Key: ev.Key})
				}
				return true
			})
			box.Children(func() {
				ui.Column().Style(style.Gap(4)).Children(func() {
					ui.Text(locales.KeysRecordTitle(cmd.label)).Style(style.FontSize(14), style.FontWeight(600), style.TextColor(p.text))
					ui.Text(cmd.id).Style(style.Font(k.w.monoFont()), style.FontSize(11), style.TextColor(p.faint), style.SingleLine(true))
				})
				edge := func() style.Color {
					if len(others.Get()) > 0 {
						return p.modifiedFg.Alpha(0.7)
					}
					return p.accent.Alpha(0.7)
				}
				ui.Row().Key("keys-record-keys").Style(style.Height(68), style.Radius(10), style.Align(style.Center),
					style.Justify(style.Center), style.Background(p.text.Alpha(0.04)), style.BorderWidth(1),
					style.BorderColor(edge), ui.Animate(&ui.Transition{Animation: motionAnimation(motionShow), Colors: true})).Children(func() {
					ui.Dynamic(func() {
						keys := strokes.Get()
						if len(keys) == 0 {
							ui.Text(locales.KeysPress()).Key("press").Style(style.FontSize(13), style.TextColor(p.faint), revealFade)
							return
						}
						k.caps(keys, true, len(others.Get()) > 0)
					})
				})
				ui.Show(func() bool { return len(others.Get()) > 0 }, func() {
					ui.Row().Key("keys-record-conflict").Style(style.Gap(8), style.Padding(8, 10), style.Radius(7),
						style.Background(p.modified.Alpha(0.12)), style.Align(style.Center), popIn).Children(func() {
						ui.Icon(iconTriangleAlert()).Style(style.FontSize(13), style.TextColor(p.modifiedFg), style.NoShrink(true))
						ui.Text(func() string { return locales.KeysConflict(strings.Join(others.Get(), ", ")) }).
							Style(style.FontSize(11.5), style.TextColor(p.text), style.Grow(1), style.Shrink(1))
					})
				})
				ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
					ui.Text(locales.KeysRecordHint()).Style(style.FontSize(11), style.LineHeight(1.4), style.TextColor(p.muted), style.Grow(1), style.Shrink(1))
					ui.Button(locales.ButtonCancel()).Key("keys-record-cancel").Style(style.NoShrink(true)).OnClick(func() {
						done(false)
					})
					ui.PrimaryButton(locales.KeysSave()).Key("keys-record-save").Style(style.NoShrink(true)).
						Disabled(func() bool { return len(strokes.Get()) == 0 }).OnClick(func() { done(true) })
				})
			})
		})
	})
}

// unconditional reports whether an entry of the file binds, or takes
// away, the keys of one of names without a condition or arguments.
func unconditional(e keymap.Entry, names []string) bool {
	return e.When == "" && len(e.Args) == 0 && slices.Contains(names, strings.TrimPrefix(e.Command, "-"))
}

// defaultRemoval is the entry that takes cmd's own shortcut away, false
// when it has none.
func defaultRemoval(cmd command) (keymap.Entry, bool) {
	st, ok := parseAccel(defaultAccel(cmd))
	if !ok {
		return keymap.Entry{}, false
	}
	return keymap.Entry{Key: st.String(), Command: "-" + cmd.id}, true
}

// setKeys gives cmd the keys in keybindings.json, in place of those it
// had, its own shortcut taken away.
func (k *keysPane) setKeys(cmd command, keys []keymap.Stroke) {
	names := commandNames(cmd.id)
	var add []keymap.Entry
	if rm, ok := defaultRemoval(cmd); ok && rm.Key != keymap.KeysString(keys) {
		add = append(add, rm)
	}
	add = append(add, keymap.Entry{Key: keymap.KeysString(keys), Command: cmd.id})
	k.edit(func(e keymap.Entry) bool { return unconditional(e, names) }, add)
}

// removeKeys takes cmd's keys away, with a toast that undoes it.
func (k *keysPane) removeKeys(cmd command) {
	var add []keymap.Entry
	if rm, ok := defaultRemoval(cmd); ok {
		add = append(add, rm)
	}
	k.replaceKeys(cmd, add, locales.KeysWereRemoved(cmd.label))
}

// resetKeys gives cmd its own shortcut back, with a toast that undoes it.
func (k *keysPane) resetKeys(cmd command) {
	k.replaceKeys(cmd, nil, locales.KeysWereReset(cmd.label))
}

// replaceKeys puts add in place of the entries that bind, or take away,
// cmd's keys without a condition, and shows message with Undo, which puts
// those entries back.
func (k *keysPane) replaceKeys(cmd command, add []keymap.Entry, message string) {
	names := commandNames(cmd.id)
	var had []keymap.Entry
	if !k.edit(func(e keymap.Entry) bool {
		if unconditional(e, names) {
			had = append(had, e)
			return true
		}
		return false
	}, add) {
		return
	}
	k.w.undoable("keys:"+cmd.id, message, func() {
		k.edit(func(e keymap.Entry) bool { return unconditional(e, names) }, had)
	})
}

// edit changes keybindings.json, as keymap.Edit does, and applies it at
// once. It reports whether it did.
func (k *keysPane) edit(drop func(keymap.Entry) bool, add []keymap.Entry) bool {
	m := k.w.m
	path := keymap.Path(m.s.Path())
	if path == "" {
		return false
	}
	defer k.w.invalidate()
	data, err := os.ReadFile(path)
	if err != nil && !os.IsNotExist(err) {
		k.w.errors = append(k.w.errors, err.Error())
		return false
	}
	out, err := keymap.Edit(data, drop, add)
	if err != nil {
		k.w.errors = append(k.w.errors, locales.KeysCouldNotEdit(err.Error()))
		return false
	}
	if err := settings.WriteFile(path, out); err != nil {
		k.w.errors = append(k.w.errors, locales.FailSave(path, err.Error()))
		return false
	}
	km, err := keymap.Parse(out)
	if len(m.wins) == 0 {
		if err == nil {
			m.keys = km
		}
	} else {
		m.reloadKeys(km, err)
	}
	return true
}
