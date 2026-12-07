package main

import (
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// recentPicker is the box of the recent folders, found by path: but the
// window's, and those not on the disk. With project tabs it has the
// window's own, and after the recent ones the projects of the rail.
type recentPicker struct {
	open  bool
	query string
	sel   int
	// dirs are the folders as the box opened, names their paths shown,
	// and results those the query matches.
	dirs    []string
	names   []string
	results []workspace.Match
	shown   string // the query the results are of
	stale   bool
}

// openRecentPicker shows the box of the recent folders.
func (a *app) openRecentPicker() {
	r := &a.recents
	*r = recentPicker{open: true, stale: true}
	r.dirs = a.recentDirs()
	r.names = make([]string, len(r.dirs))
	for i, dir := range r.dirs {
		r.names[i] = shortenHome(dir)
	}
}

// recentDirs are the folders of the box of the recent folders: the recent
// ones but the window's, or with project tabs all of them, then the
// projects of the rail not among them, in its order. Those are open, so
// neither the disk nor a remote host is asked of them.
func (a *app) recentDirs() []string {
	if !a.settings.ProjectTabs {
		return a.settings.RecentExcept(a.root)
	}
	dirs := a.settings.RecentExcept("")
	seen := make(map[string]bool, len(dirs))
	for _, d := range dirs {
		seen[remote.Clean(d)] = true
	}
	for _, p := range a.host.railProjects() {
		dir := p.folder()
		if dir == "" {
			continue
		}
		if key := remote.Clean(dir); !seen[key] {
			seen[key] = true
			dirs = append(dirs, dir)
		}
	}
	return dirs
}

func (a *app) closeRecentPicker() {
	a.recents = recentPicker{}
	if a.focus != paneTerminal {
		a.focusColumn()
	}
}

// chooseRecent opens the folder of a row in the window, or with newWin in
// a window of its own.
func (a *app) chooseRecent(i int, newWin bool) {
	r := &a.recents
	if i < 0 || i >= len(r.results) {
		return
	}
	dir := r.dirs[r.results[i].Index]
	a.closeRecentPicker()
	if !newWin && a.folder() != "" && remote.Clean(dir) == remote.Clean(a.folder()) {
		// The project shown, of the rail.
		return
	}
	if newWin {
		a.host.newWindow(dir)
	} else {
		a.switchFolder(dir)
	}
}

// recentPickerView shows the box of the recent folders while it is open.
func (a *app) recentPickerView() {
	ui.Show(func() bool { a.uiChanges(); return a.recents.open }, a.recentSheet)
}

func (a *app) recentSheet() {
	r := &a.recents
	value := ui.NewSignal(r.query)
	refresh := func() {
		if r.stale || r.shown != r.query {
			query := strings.TrimSpace(r.query)
			r.results = workspace.Fuzzy(r.names, query, 60)
			if query == "" {
				r.results = r.results[:0]
				for i := range r.names {
					r.results = append(r.results, workspace.Match{Index: i})
				}
			}
			r.shown, r.stale, r.sel = r.query, false, 0
		}
	}
	ui.Watch(a.uiChanges, func(_, _ uint64) { value.Set(r.query); refresh() })
	a.modalSheet(func() bool { a.closeRecentPicker(); return true }, func(box ui.Element) {
		box.Style(s.Width(560), s.Overflow(s.Clip)).Label(locales.RecentLabel()).Children(func() {
			choose := func(i int, newWindow bool) { a.chooseRecent(i, newWindow); a.changed() }
			a.pickerTextField(value, "recent-input", locales.RecentLabel, locales.RecentPlaceholder, func() *ui.SVG { return iconFolderOpen() }, func() {
				r.query = value.Peek()
				refresh()
				a.changed()
			}, func(k ui.TextKey) bool {
				switch k.Key {
				case ui.KeyDown:
					r.sel = min(r.sel+1, max(0, len(r.results)-1))
				case ui.KeyUp:
					r.sel = max(r.sel-1, 0)
				case ui.KeyEnter:
					choose(r.sel, k.Mods&ui.Cmd != 0)
					return true
				default:
					return false
				}
				a.changed()
				return true
			})
			ui.DynamicOn(func() string { a.uiChanges(); return r.shown }, func(_ string) {
				if len(r.results) == 0 {
					msg := locales.RecentNoMatches()
					if len(r.dirs) == 0 {
						msg = locales.RecentNone()
					}
					ui.Text(msg).Style(s.FontSize(13), s.TextColor(a.pal.muted), s.Padding(12, 16))
					return
				}
				ui.ScrollView().Key("recent-results").Style(s.MaxHeight(380), s.Padding(6)).Children(func() {
					for i, match := range r.results {
						name := r.names[match.Index]
						a.pickerOption("recent:"+name, locales.RecentOpenLabel(r.dirs[match.Index]),
							func() bool { a.uiChanges(); return r.sel == i },
							func(mods ui.Modifiers) { choose(i, mods&ui.Cmd != 0) },
							func() { a.recentRow(name, match.Positions) },
						)
					}
				})
			})
			a.quickFooter(false, locales.QuickOpenAction(), locales.RecentNewWindowTip(keyText("CmdOrCtrl+Enter")), false, false)
		})
	})
}

func (a *app) recentRow(name string, positions []int) {
	p := a.pal
	ui.Icon(iconFolder()).Style(s.FontSize(15), s.TextColor(p.accent))
	base := strings.LastIndexByte(name, '/') + 1
	ui.Spans(a.matchSpans(name[base:], base, positions, p.text)).Style(s.FontSize(13), s.SingleLine(true), s.NoShrink(true))
	if base > 1 {
		ui.Spans(a.matchSpans(name[:base-1], 0, positions, p.faint)).Style(s.FontSize(12), s.SingleLine(true), s.Shrink(1))
	}
}
