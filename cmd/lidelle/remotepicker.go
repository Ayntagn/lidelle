package main

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// remotePicker is the box that connects to a host and chooses a folder
// on it: first the hosts, of ~/.ssh/config and those connected to before,
// then, once connected, the folders of the host.
type remotePicker struct {
	open bool
	// wsl lists distributions, not SSH hosts. The folder stage is the same.
	wsl   bool
	stage pickStage
	query string
	sel   int
	err   string
	// toEnd puts the caret at the end of the query, which the box changed.
	toEnd bool

	// hosts are the hosts to choose from, names their rows, recent those
	// of the recent folders, with the folder opened last on each, resolved
	// who and where each signs in as, as ssh's config says, and results
	// those the query matches.
	hosts    []string
	recent   map[string]string
	resolved map[string]string
	results  []workspace.Match
	shown    string
	stale    bool

	// conn is the connection to the host chosen, held while the box is
	// open, and unsub stops following it; since is when it started to
	// connect.
	conn  *remote.Conn
	unsub func()
	since time.Time
	// dir is the folder listed on the host, dirs its folders, listing set
	// while it is read and listErr why it could not be; checking is set
	// while the folder to open is looked at.
	dir      string
	dirs     []string
	listErr  error
	listing  bool
	listed   string
	checking bool
}

type pickStage int

const (
	pickHost pickStage = iota
	pickConnecting
	pickFolder
)

// The rows of the folders that are not folders in the one listed: the
// folder typed, to open it, and the one above.
const (
	rowOpen   = ""
	rowParent = ".."
)

// recentHosts are the hosts of the recent folders, the latest first, with
// the folder opened last on each.
func (a *app) recentHosts() ([]string, map[string]string) {
	var hosts []string
	last := map[string]string{}
	for _, d := range a.settings.Recent {
		kind, ok := remote.KindOf(d)
		if !ok || kind != remote.KindSSH {
			continue
		}
		h, rp, ok := remote.Split(d)
		if !ok || slices.Contains(hosts, h) {
			continue
		}
		hosts = append(hosts, h)
		last[h] = rp
	}
	return hosts, last
}

// openRemotePicker shows the box of the hosts.
func (a *app) openRemotePicker() {
	if !remoteSupported {
		return
	}
	a.closeRemotePicker()
	r := &a.remotePick
	*r = remotePicker{open: true, stale: true, resolved: map[string]string{}}
	r.hosts, r.recent = a.recentHosts()
	for _, h := range remote.ConfigHosts() {
		if !slices.Contains(r.hosts, h) {
			r.hosts = append(r.hosts, h)
		}
	}
	// Who and where each signs in as, which ssh -G tells: known at once
	// for those asked before, the others a few at a time.
	var ask []string
	for _, h := range r.hosts {
		if s, ok := remote.Resolved(h); ok {
			r.resolved[h] = s
		} else {
			ask = append(ask, h)
		}
	}
	go func() {
		var wg sync.WaitGroup
		gate := make(chan struct{}, 4)
		for _, h := range ask {
			wg.Add(1)
			gate <- struct{}{}
			go func() {
				defer func() { <-gate; wg.Done() }()
				if s := remote.Resolve(h); s != "" {
					a.post(func() {
						if a.remotePick.resolved != nil {
							a.remotePick.resolved[h] = s
						}
					})
				}
			}()
		}
		wg.Wait()
	}()
}

// openWSLPicker lists installed distributions, then a folder in the one
// chosen. With none installed, it says so and opens nothing.
func (a *app) openWSLPicker() {
	if !wslAvailable() {
		return
	}
	go func() {
		names, err := remote.Distros()
		a.post(func() {
			if err != nil || len(names) == 0 {
				a.fail("%s", locales.WslNoDistro())
				return
			}
			a.showWSLDistros(names)
		})
	}()
}

// showWSLDistros opens the box on names. Recent WSL folders stay out of
// the SSH host list.
func (a *app) showWSLDistros(names []string) {
	a.closeRemotePicker()
	r := &a.remotePick
	*r = remotePicker{open: true, wsl: true, stale: true, hosts: names, recent: map[string]string{}}
	for _, d := range a.settings.Recent {
		kind, ok := remote.KindOf(d)
		if !ok || kind != remote.KindWSL {
			continue
		}
		h, rp, ok := remote.Split(d)
		if !ok || r.recent[h] != "" {
			continue
		}
		r.recent[h] = rp
	}
}

// openRemoteFolder shows the box of the folders of the folder's host, or
// of the hosts for a folder of this machine.
func (a *app) openRemoteFolder() {
	if a.conn == nil || a.link.kind != linkOnline {
		a.openRemotePicker()
		return
	}
	a.openRemotePicker()
	a.chooseHost(a.conn.Host)
}

// openSSHConfig opens this machine's SSH config, whose hosts the box
// lists, in a tab: in a remote window too, as it is this machine that
// connects. A missing config is made, empty and private as ssh wants it.
// A linked one, as dotfile managers make it, opens where it points, so
// saving it keeps the link.
func (a *app) openSSHConfig() {
	home, err := os.UserHomeDir()
	if err != nil {
		a.fail("%s", err)
		return
	}
	path := filepath.Join(home, ".ssh", "config")
	if err := makeSSHConfig(path); err != nil {
		a.fail("%s", locales.FailOpen(filepath.Base(path), err.Error()))
		return
	}
	if info, err := os.Lstat(path); err == nil && info.Mode()&fs.ModeSymlink != 0 {
		if real, err := filepath.EvalSymlinks(path); err == nil {
			path = real
		}
	}
	a.closeRemotePicker()
	a.openFile(path, true)
}

// makeSSHConfig makes an empty ssh config where there is none, in a
// folder only its owner reads, leaving one there, or its folder, as it is.
func makeSSHConfig(path string) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if errors.Is(err, fs.ErrExist) {
		return nil
	}
	if err != nil {
		return err
	}
	return f.Close()
}

// closeRemotePicker hides the box, letting go of the connection it held,
// which ends unless a folder uses it.
func (a *app) closeRemotePicker() {
	r := &a.remotePick
	if !r.open {
		return
	}
	r.open = false
	a.releasePick()
	if a.focus != paneTerminal {
		a.focusColumn()
	}
}

func (a *app) releasePick() {
	r := &a.remotePick
	if r.conn != nil {
		r.unsub()
		c := r.conn
		r.conn, r.unsub = nil, nil
		go c.Release()
	}
}

// chooseHost connects to host, then lists its folders.
func (a *app) chooseHost(host string) {
	if a.remotePick.wsl {
		a.chooseDistro(host)
		return
	}
	r := &a.remotePick
	host = strings.TrimSpace(host)
	if err := remote.CheckHost(host); err != nil {
		r.err = err.Error()
		return
	}
	a.releasePick()
	c := remote.For(host)
	c.Acquire()
	r.conn, r.err, r.since = c, "", time.Now()
	r.unsub = c.Subscribe(func() { a.post(a.pickConnChanged) })
	r.stage, r.query = pickConnecting, ""
	c.Connect()
	a.pickConnChanged()
}

// chooseDistro connects to an installed distribution, then lists its
// folders. A name that is not in the list is not passed to wsl -d.
func (a *app) chooseDistro(name string) {
	r := &a.remotePick
	name = strings.TrimSpace(name)
	if !slices.Contains(r.hosts, name) {
		r.err = locales.WslNoDistro()
		return
	}
	a.releasePick()
	c, _, ok := remote.Lookup(remote.WSLPath(name, "/"))
	if !ok {
		r.err = remote.WSLUnavailable()
		return
	}
	c.Acquire()
	r.conn, r.err, r.since = c, "", time.Now()
	r.unsub = c.Subscribe(func() { a.post(a.pickConnChanged) })
	r.stage, r.query = pickConnecting, ""
	c.Connect()
	a.pickConnChanged()
}

// cancelConnect goes back from connecting to the hosts, with the host
// chosen typed.
func (a *app) cancelConnect() {
	r := &a.remotePick
	if r.conn == nil {
		return
	}
	host := r.conn.Host
	a.releasePick()
	r.stage, r.query, r.err, r.sel, r.toEnd = pickHost, host, "", 0, true
}

// pickConnChanged follows the connection of the box: once connected, it
// lists the home folder, or the folder of the host opened last.
func (a *app) pickConnChanged() {
	r := &a.remotePick
	if !r.open || r.conn == nil || r.stage != pickConnecting {
		return
	}
	switch s, err := r.conn.State(); s {
	case remote.Connected:
		start := r.conn.Info().Home
		for _, d := range a.settings.Recent {
			kind, ok := remote.KindOf(d)
			if !ok || kind != r.conn.Kind() || d == a.root {
				continue
			}
			host, rp, ok := remote.Split(d)
			if ok && host == r.conn.Host {
				start = rp
				break
			}
		}
		r.stage, r.sel, r.toEnd = pickFolder, 0, true
		r.query = strings.TrimSuffix(start, "/") + "/"
		r.listed = ""
	case remote.Offline:
		r.stage, r.toEnd = pickHost, true
		r.query = r.conn.Host
		if err != nil {
			r.err = err.Error()
		} else {
			r.err = locales.PickCouldNotConnect(r.conn.Host)
		}
		a.releasePick()
	}
}

// pickDir is the folder the query of the box lists, and the start of the
// name of the folder in it typed so far.
func pickDir(query string) (dir, prefix string) {
	q := strings.TrimSpace(query)
	if q == "" {
		return "/", ""
	}
	if strings.HasSuffix(q, "/") {
		return path.Clean(q), ""
	}
	return path.Dir(path.Clean(q)), path.Base(q)
}

// windowsQuery makes a query of a Windows host typed as Windows spells
// paths, C:\Users or C:, the path the editor knows it by, /C:/Users/.
func windowsQuery(query string) string {
	if len(query) < 2 || query[1] != ':' || !unicode.IsLetter(rune(query[0])) || len(query) > 2 && query[2] != '\\' && query[2] != '/' {
		return query
	}
	q := "/" + strings.ToUpper(query[:1]) + strings.ReplaceAll(query[1:], `\`, "/")
	if len(q) == 3 {
		q += "/"
	}
	return q
}

// expandHome makes a query that starts with ~ start with the home folder
// of the host instead, as a shell would.
func expandHome(query, home string) string {
	if home == "" {
		return query
	}
	switch {
	case query == "~":
		return strings.TrimSuffix(home, "/") + "/"
	case strings.HasPrefix(query, "~/"):
		return strings.TrimSuffix(home, "/") + query[1:]
	}
	return query
}

// listPick reads the folders of the folder the query names, in the
// background, when it changed.
func (a *app) listPick() {
	r := &a.remotePick
	dir, _ := pickDir(r.query)
	if r.conn == nil || r.listing || dir == r.listed || !strings.HasPrefix(dir, "/") {
		return
	}
	r.listing, r.listed = true, dir
	c := r.conn
	go func() {
		entries, err := c.ReadDir(dir)
		a.post(func() {
			r.listing = false
			if r.conn != c || r.listed != dir {
				return
			}
			r.dir, r.dirs, r.listErr = dir, nil, err
			for _, e := range entries {
				if e.Dir {
					r.dirs = append(r.dirs, e.Name)
				}
			}
			slices.SortFunc(r.dirs, func(x, y string) int {
				// Hidden folders last.
				if hx, hy := strings.HasPrefix(x, "."), strings.HasPrefix(y, "."); hx != hy {
					if hx {
						return 1
					}
					return -1
				}
				return strings.Compare(strings.ToLower(x), strings.ToLower(y))
			})
		})
	}()
}

// pickRows are the rows of the folders of the box: the folder typed, to
// open it, the one above it, then the folders in it whose names start as
// the query's last part does.
func (a *app) pickRows() []string {
	r := &a.remotePick
	dir, prefix := pickDir(r.query)
	rows := []string{rowOpen}
	if prefix == "" && dir != "/" {
		rows = append(rows, rowParent)
	}
	if r.dir != dir {
		return rows
	}
	for _, name := range r.dirs {
		if strings.HasPrefix(strings.ToLower(name), strings.ToLower(prefix)) &&
			(prefix != "" || !strings.HasPrefix(name, ".")) {
			rows = append(rows, name)
		}
	}
	return rows
}

// pickFolderRow goes into the folder of a row, or up for the one above,
// or opens the folder typed for the first, as it is there.
func (a *app) pickFolderRow(i int) {
	r := &a.remotePick
	rows := a.pickRows()
	if i < 0 || i >= len(rows) {
		return
	}
	dir, _ := pickDir(r.query)
	switch rows[i] {
	case rowParent:
		r.query = strings.TrimSuffix(path.Dir(dir), "/") + "/"
		r.sel, r.err, r.toEnd = 0, "", true
		return
	case rowOpen:
	default:
		r.query = path.Join(dir, rows[i]) + "/"
		r.sel, r.err, r.toEnd = 0, "", true
		return
	}
	target := path.Clean(strings.TrimSpace(r.query))
	if !strings.HasPrefix(target, "/") {
		r.err = locales.EnterPathFromRoot()
		return
	}
	if r.checking || r.conn == nil {
		return
	}
	r.checking, r.err = true, ""
	c := r.conn
	go func() {
		info, err := c.Stat(target)
		a.post(func() {
			r.checking = false
			if r.conn != c || !r.open {
				return
			}
			switch {
			case errors.Is(err, fs.ErrNotExist):
				r.err = locales.PickNoFolder(target)
			case err != nil:
				r.err = err.Error()
			case !info.IsDir():
				r.err = locales.PickNotFolder(target)
			default:
				a.openRemote(c.Path(target))
			}
		})
	}()
}

// openRemote opens a remote folder as Open Folder opens one: in the
// window when it shows nothing, else in a window, or a project tab, of
// its own.
func (a *app) openRemote(dir string) {
	// The folder holds the connection before the box lets go of it.
	if a.blank() {
		a.switchFolder(dir)
	} else {
		a.host.newWindow(dir)
	}
	a.closeRemotePicker()
}

// pickRowH is the height of a row of the box.
const pickRowH = 30

// remotePickerView shows the box of the hosts, or of the folders of the
// host chosen, while it is open.
func (a *app) remotePickerView() {
	ui.Show(func() bool { a.uiChanges(); return a.remotePick.open }, a.remotePickerSheet)
}

func (a *app) remotePickerSheet() {
	r := &a.remotePick
	refresh := func() {
		typed := strings.TrimSpace(r.query)
		switch r.stage {
		case pickHost:
			if r.stale || r.shown != r.query {
				r.results = workspace.Fuzzy(r.hosts, typed, 60)
				if typed == "" {
					r.results = r.results[:0]
					for i := range r.hosts {
						r.results = append(r.results, workspace.Match{Index: i})
					}
				}
				r.shown, r.stale, r.sel = r.query, false, 0
			}
		case pickFolder:
			a.listPick()
		}
	}
	ui.Watch(a.uiChanges, func(_, _ uint64) { refresh() })
	hasExtra := func(typed string) bool {
		return r.stage == pickHost && !r.wsl && typed != "" && !slices.Contains(r.hosts, typed)
	}
	choose := func(i int) {
		typed := strings.TrimSpace(r.query)
		switch r.stage {
		case pickHost:
			if hasExtra(typed) {
				i--
				if i == -1 {
					a.chooseHost(typed)
					break
				}
			}
			if i >= 0 && i < len(r.results) {
				a.chooseHost(r.hosts[r.results[i].Index])
			} else if typed != "" && !r.wsl {
				a.chooseHost(typed)
			}
		case pickFolder:
			a.pickFolderRow(i)
		}
		a.changed()
	}
	title := func() string {
		a.uiChanges()
		if r.stage != pickHost && r.conn != nil {
			return locales.PickFolderTitle(r.conn.Host)
		}
		if r.wsl {
			return locales.PickWSLTitle()
		}
		return locales.PickConnectTitle()
	}
	a.modalSheet(func() bool { a.closeRemotePicker(); return true }, func(box ui.Element) {
		box.Style(style.Width(600), style.Overflow(style.Clip)).Label(title).Focusable().FocusRing(false)
		box.OnKey(func(k ui.KeyEvent) bool {
			if k.Key == ui.KeyEscape && k.Mods == 0 && r.stage == pickConnecting {
				a.cancelConnect()
				a.changed()
				return true
			}
			return false
		})
		ui.Watch(func() pickStage { a.uiChanges(); return r.stage }, func(stage, _ pickStage) {
			if stage == pickConnecting {
				box.Focus()
			}
		})
		box.Children(func() {
			ui.DynamicOn(func() pickStage { a.uiChanges(); return r.stage }, func(stage pickStage) {
				a.pickHeader(stage, title, refresh, choose, hasExtra)
			})
			ui.Show(func() bool { a.uiChanges(); return r.err != "" }, func() {
				ui.Row().Style(style.Margin(8, 8, 0), style.Padding(8, 10), style.Gap(8), style.Radius(6), style.Align(style.Start), style.Background(a.pal.danger.Alpha(0.10))).Children(func() {
					ui.Icon(iconX()).Style(style.FontSize(13), style.TextColor(a.pal.danger), style.Margin(1, 0, 0))
					ui.Text(func() string { a.uiChanges(); return r.err }).Style(style.FontSize(12.5), style.TextColor(a.pal.text), style.Shrink(1), style.Grow(1))
				})
			})
			type resultKey struct {
				stage                   pickStage
				query, hosts, dir, dirs string
				conn                    *remote.Conn
				listErr                 string
			}
			ui.DynamicOn(func() resultKey {
				a.uiChanges()
				key := resultKey{stage: r.stage, query: r.query, conn: r.conn}
				if r.stage == pickHost {
					key.hosts = strings.Join(r.hosts, "\x00")
				} else if r.stage == pickFolder {
					key.dir, key.dirs = r.dir, strings.Join(r.dirs, "\x00")
					if r.listErr != nil {
						key.listErr = r.listErr.Error()
					}
				}
				return key
			}, func(k resultKey) {
				switch k.stage {
				case pickHost:
					typed := strings.TrimSpace(r.query)
					a.pickHostRows(hasExtra(typed), typed, choose)
				case pickConnecting:
					a.pickConnecting()
				case pickFolder:
					a.pickFolderRows(a.pickRows(), choose)
				}
			})
			ui.DynamicOn(func() pickStage { a.uiChanges(); return r.stage }, func(stage pickStage) {
				switch stage {
				case pickFolder:
					a.quickFooter(false, locales.QuickOpenOrGoIn(), locales.PickTabGoesIn(), false, false)
				case pickConnecting:
					a.connectingFooter()
				case pickHost:
					action, signs := locales.QuickConnectAction(), locales.PickSignsIn()
					if r.wsl {
						action, signs = locales.PickWSLOpen(), locales.PickWSLOpens()
					}
					a.quickFooter(false, action, signs, false, false)
				}
			})
		})
	})
}

// pickHeader holds the query across updates to its suggestions.
func (a *app) pickHeader(stage pickStage, title func() string, refresh func(), choose func(int), hasExtra func(string) bool) {
	c := ui.Current()
	r, p := &a.remotePick, a.pal
	ui.Row().Style(style.Height(46), style.Padding(0, 14), style.Gap(10), style.Align(style.Center), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(func() {
		icon := iconServer()
		if stage == pickFolder {
			icon = iconFolderOpen()
		}
		ui.Icon(icon).Style(style.FontSize(16), style.TextColor(p.muted))
		if stage == pickConnecting {
			if r.conn != nil {
				label := locales.RemoteConnectingTo(r.conn.Host)
				if r.wsl {
					label = locales.PickWSLStarting(r.conn.Host)
				}
				ui.Text(label).Style(style.FontSize(14), style.TextColor(p.text), style.Grow(1), style.SingleLine(true))
				ui.Spinner().Style(style.Width(13), style.Height(13))
			}
			return
		}
		placeholder := locales.PickConnectPlaceholder()
		if stage == pickFolder {
			placeholder = locales.PickFolderPlaceholder()
		} else if r.wsl {
			placeholder = locales.PickWSLPlaceholder()
		}
		value := ui.NewSignal(r.query)
		in := ui.TextInputBase(value).Placeholder(placeholder)
		a.textKeys(in.Element).Key(fmt.Sprintf("remote-input-%d", stage)).Style(style.Grow(1), style.FontSize(14)).AutoFocus().Label(title)
		toEnd := func() {
			query := r.query
			r.toEnd = false
			c.Post(func() {
				if in.Valid() && value.Peek() == query {
					n := utf8.RuneCountInString(query)
					in.SetTextSelection(n, n)
				}
			})
		}
		ui.Watch(a.uiChanges, func(_, _ uint64) {
			value.Set(r.query)
			if r.toEnd {
				toEnd()
			}
		})
		in.OnChange(func() {
			r.query, r.err = value.Peek(), ""
			if stage == pickFolder && r.conn != nil {
				q := expandHome(r.query, r.conn.Info().Home)
				if r.conn.Windows() {
					q = windowsQuery(q)
				}
				if q != r.query {
					r.query = q
					value.Set(q)
					toEnd()
				}
			}
			refresh()
			a.changed()
		}).OnTextKey(func(k ui.TextKey) bool {
			switch k.Key {
			case ui.KeyDown, ui.KeyUp:
				count := len(r.results)
				if stage == pickFolder {
					count = len(a.pickRows())
				} else if hasExtra(strings.TrimSpace(r.query)) {
					count++
				}
				by := 1
				if k.Key == ui.KeyUp {
					by = -1
				}
				r.sel = clampInt(r.sel+by, 0, max(count-1, 0))
			case ui.KeyTab:
				if stage != pickFolder || k.Mods != 0 {
					return false
				}
				sel := r.sel
				if sel == 0 {
					match := -1
					for i, name := range a.pickRows() {
						if name != rowOpen && name != rowParent {
							if match >= 0 {
								match = -1
								break
							}
							match = i
						}
					}
					sel = match
				}
				if sel > 0 {
					a.pickFolderRow(sel)
				}
			case ui.KeyEnter:
				choose(r.sel)
				return true
			default:
				return false
			}
			a.changed()
			return true
		})
		ui.Show(func() bool { a.uiChanges(); return r.checking || r.listing }, func() {
			ui.Spinner().Style(style.Width(12), style.Height(12))
		})
		if stage == pickHost && !r.wsl {
			a.barButton("remote-config", locales.PickSshConfig()).Style(style.NoShrink(true)).
				Label(locales.CmdRemoteOpenConfig()).Tooltip("~/.ssh/config").OnClick(func() { a.post(a.openSSHConfig) })
		}
		if stage == pickFolder && r.conn != nil {
			ui.Row().Style(style.Height(22), style.Padding(0, 8), style.Gap(5), style.Radius(11), style.Align(style.Center), style.NoShrink(true), style.Background(p.accent.Alpha(0.12))).Children(func() {
				ui.Icon(iconServer()).Style(style.FontSize(11), style.TextColor(p.accent))
				ui.Text(r.conn.Host).Style(style.FontSize(11.5), style.FontWeight(500), style.TextColor(p.accent), style.SingleLine(true))
			})
		}
	})
}

// pickSection is the title of a group of rows of the box.
func (a *app) pickSection(title string) {
	ui.Text(strings.ToUpper(title)).Style(style.FontSize(10.5), style.FontWeight(600), style.LetterSpacing(0.7), style.TextColor(a.pal.faint), style.Padding(10, 10, 4))
}

// pickHostRows are the rows of the hosts of the box: the host typed, then
// those the query matches, with no query the recent ones, then those of
// ssh's config.
func (a *app) pickHostRows(extra bool, typed string, choose func(int)) {
	r := &a.remotePick
	p := a.pal
	if !extra && len(r.results) == 0 {
		ui.Column().Style(style.Padding(22, 16), style.Gap(6), style.Align(style.Center)).Children(func() {
			msg, tip := locales.PickNoHosts(), locales.PickNoHostsTip()
			if r.wsl {
				msg, tip = locales.WslNoDistro(), ""
				if typed != "" {
					msg = locales.PickWSLNoMatch(typed)
				}
			} else if typed != "" {
				msg, tip = locales.PickNoHostsMatch(typed), locales.PickConnectAnyway()
			}
			ui.Icon(iconServer()).Style(style.FontSize(22), style.TextColor(p.faint))
			ui.Text(msg).Style(style.FontSize(13), style.FontWeight(500), style.TextColor(p.text))
			if tip != "" {
				ui.Text(tip).Style(style.FontSize(12), style.TextColor(p.muted), style.TextAlign(style.Center))
			}
		})
		return
	}
	ui.ScrollView().Key("remote-hosts").Style(style.MaxHeight(400)).Style(style.Padding(4, 6, 6)).Children(func() {
		i := 0
		if extra {
			a.pickRow(0, "remote-typed", iconPlus(), []ui.Span{{Text: locales.PickConnectToPrefix(), Style: style.TextColor(p.muted)}, {Text: typed, Style: style.Of(style.TextColor(p.text), style.FontWeight(600))}}, "", "", choose)
			i++
		}
		grouped := typed == ""
		section := ""
		for _, m := range r.results {
			h := r.hosts[m.Index]
			last, recent := r.recent[h]
			if grouped {
				s := locales.PickSshConfig()
				if r.wsl {
					s = locales.PickWSLDistributions()
				}
				if recent {
					s = locales.PickRecent()
				}
				if s != section {
					section = s
					a.pickSection(s)
				}
			}
			icon := iconServer()
			if recent {
				icon = iconClock()
			}
			trail := ""
			if recent {
				trail = a.homeShort(h, last)
			}
			a.pickRow(i, "remote-host:"+h, icon, a.matchSpans(h, 0, m.Positions, p.text), r.resolved[h], trail, choose)
			i++
		}
	})
}

// homeShort is a path of a host with its home folder as ~, when the
// connection knows it.
func (a *app) homeShort(host, p string) string {
	if host == "" {
		return p
	}
	var home string
	if c := a.remotePick.conn; c != nil && c.Host == host {
		home = c.Info().Home
	} else if !a.remotePick.wsl {
		home = remote.For(host).Info().Home
	}
	if home != "" && home != "/" && (p == home || strings.HasPrefix(p, home+"/")) {
		return "~" + p[len(home):]
	}
	return p
}

// pickConnecting shows how the connection of the box goes while it
// connects: who it signs in as, and, once it takes a while, for how long.
func (a *app) pickConnecting() {
	r := &a.remotePick
	p := a.pal
	if r.conn == nil {
		return
	}
	host := r.conn.Host
	c := ui.Current()
	started := r.since
	if started.IsZero() {
		started = c.Now()
	}
	elapsed := ui.NewSignal(0)
	var cancel func()
	var tick func()
	tick = func() {
		duration := max(c.Now().Sub(started), 0)
		elapsed.Set(int(duration / time.Second))
		next := max(3*time.Second, (duration/time.Second+1)*time.Second)
		cancel = c.After(next-duration, tick)
	}
	tick()
	ui.OnCleanup(func() { cancel() })
	ui.Column().Style(style.Padding(26, 20, 24)).Style(style.Gap(8), style.Align(style.Center)).Children(func() {
		if r.wsl {
			ui.Text(locales.PickWSLStarting(host)).Style(style.FontSize(13.5), style.FontWeight(500), style.TextColor(p.text))
			ui.Text(locales.PickWSLOpening()).Style(style.FontSize(12), style.TextColor(p.muted), style.SingleLine(true))
		} else {
			ui.Text(locales.PickSigningIn(host)).Style(style.FontSize(13.5), style.FontWeight(500), style.TextColor(p.text))
			detail := r.resolved[host]
			if detail == "" || detail == host {
				detail = locales.PickWithKeys()
			} else {
				detail = locales.PickAs(detail)
			}
			ui.Text(detail).Style(style.FontSize(12), style.TextColor(p.muted), style.SingleLine(true))
		}
		ui.Show(func() bool { return elapsed.Get() >= 3 }, func() {
			ui.Text(func() string { return locales.PickWaiting(elapsed.Get()) }).Style(style.FontSize(12), style.TextColor(p.faint))
		})
	})
}

// pickFolderRows are the rows of the folders of the box, or why it has
// none.
func (a *app) pickFolderRows(rows []string, choose func(int)) {
	r := &a.remotePick
	p := a.pal
	dir, prefix := pickDir(r.query)
	target := path.Clean(strings.TrimSpace(r.query))
	host := ""
	if r.conn != nil {
		host = r.conn.Host
	}
	ui.ScrollView().Key("remote-folders").Style(style.MaxHeight(400), style.Padding(6)).Children(func() {
		dirs := 0
		for i, name := range rows {
			switch name {
			case rowOpen:
				label := []ui.Span{{Text: locales.PickOpenPrefix(), Style: style.TextColor(p.muted)}, {Text: path.Base(target), Style: style.Of(style.TextColor(p.text), style.FontWeight(600))}}
				a.pickRow(i, "remote-open", iconFolderOpen(), label, a.homeShort(host, target), "", choose)
			case rowParent:
				a.pickRow(i, "remote-parent", iconParent(), []ui.Span{{Text: "..", Style: style.TextColor(p.text)}}, a.homeShort(host, path.Dir(dir)), "", choose)
			default:
				if dirs == 0 {
					a.pickSection(locales.PickFoldersIn(path.Base(dir)))
				}
				dirs++
				spans := []ui.Span{{Text: name, Style: style.TextColor(p.text)}}
				if n := len(prefix); n > 0 && n <= len(name) {
					spans = []ui.Span{{Text: name[:n], Style: style.Of(style.TextColor(p.accent), style.FontWeight(650))}, {Text: name[n:], Style: style.TextColor(p.text)}}
				}
				a.pickRow(i, "remote-dir:"+name, iconFolder(), spans, "", "", choose)
			}
		}
		if dirs > 0 {
			return
		}
		msg := ""
		switch {
		case r.dir != dir:
			msg = locales.PickReading(dir)
		case r.listErr != nil:
			msg = locales.PickCouldNotRead(dir, r.listErr.Error())
		case prefix != "":
			msg = locales.PickNoFoldersStart(path.Base(dir), prefix)
		default:
			msg = locales.PickNoFolders(path.Base(dir))
		}
		ui.Text(msg).Style(style.FontSize(12.5), style.TextColor(p.muted)).Style(style.Padding(10, 10, 6))
	})
}

// pickRow is a row of the box, chosen by click or Enter: an icon, its
// label, a detail after it, and trail at its end.
func (a *app) pickRow(i int, key string, icon *ui.SVG, label []ui.Span, detail, trail string, choose func(int)) {
	r, p := &a.remotePick, a.pal
	var text strings.Builder
	for _, span := range label {
		text.WriteString(span.Text)
	}
	on := func() bool { a.uiChanges(); return i == r.sel }
	a.pickerOption(key, text.String(), on, func(_ ui.Modifiers) { choose(i) }, func() {
		ui.Icon(icon).Style(style.FontSize(15), style.TextColor(func() style.Color {
			if on() {
				return a.pal.accent
			}
			return a.pal.muted
		}))
		ui.Spans(label).Style(style.FontSize(13), style.SingleLine(true), style.NoShrink(true))
		if detail != "" {
			ui.Text(detail).Style(style.FontSize(12), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1))
		}
		if trail != "" {
			ui.Spacer()
			ui.Text(trail).Style(style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1))
		}
	}).Style(style.Height(pickRowH), style.Padding(0, 10))
}

// connectingFooter is the footer of the box while it connects: Escape
// goes back to the hosts.
func (a *app) connectingFooter() {
	p := a.pal
	ui.Row().Style(style.Height(30), style.Padding(0, 14), style.Gap(6), style.Align(style.Center), style.Background(p.hover), style.BorderColor(p.border), style.BorderWidth(1, 0, 0, 0)).Children(func() {
		a.keycaps("esc")
		ui.Text(locales.QuickCancel()).Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true))
	})
}
