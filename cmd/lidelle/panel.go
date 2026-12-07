package main

import (
	"cmp"
	"errors"
	"fmt"

	"io"
	"lidelle/internal/agents"
	"lidelle/internal/keymap"
	"lidelle/internal/remote"
	"lidelle/internal/settings"
	"lidelle/internal/termstatus"
	"lidelle/locales"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/style"
	mtransfer "github.com/egoist/mygo/transfer"
	"github.com/egoist/mygo/ui"
)

// session is a terminal: one of the panel, or one a tab of a column
// shows.
type session struct {
	id    int
	term  *terminal.Terminal
	title string
	dir   string
	// exitCode is the last program exit reported by the connection.
	exitCode int
	// prompt is what goes to the agent once one starts in the terminal,
	// as Work on Issue hands it, and promptOf what it is of, as "#12".
	prompt, promptOf string
	view             ui.Element // its view, which takes the keyboard
	focusNext        bool
	tab              *colTab // the tab that shows it, nil for one of the panel
	// lost is set while a terminal of a host waits for the connection
	// that ended it, to start again.
	lost bool
	// Windows SSH terminals retry independently while the workspace stays online.
	sshRetries int
	sshRetryAt time.Time
	// hc is the address of the terminal of herdr-core the shell runs in,
	// "" for one that runs here.
	hc string
	// attach is the address of the terminal of herdr-core this terminal
	// shows by running hc attach here, which closing it, or Ctrl+\, ends
	// without ending the shell there. "" for one that runs a shell.
	// attachEnded is set once its hc attach ended as it started, which
	// asking for the address again replaces.
	attach      string
	attachEnded bool
	// attached is when the view last attached to it, and hcNew is set
	// until the first attach of a shell just started, which has no
	// history to show.
	attached time.Time
	hcNew    bool
	// hcStarting is set while its shell starts in herdr-core, in the
	// background, and the terminal shows nothing.
	hcStarting bool
	hcWait     *hcWait
	// hcReady is when its shell in herdr-core last came to be attached,
	// having started or its machine come back, which the terminal shows
	// for a moment.
	hcReady time.Time
	// waitSince is when it last began to wait, to start in herdr-core or
	// for its connection or machine.
	waitSince time.Time
	// find is its find bar's: open, what it looks for, how the search
	// goes, as OnSearch tells, and back set when the last step went
	// toward newer output, which rolls the count down.
	findOpen  bool
	findQuery string
	found     terminal.SearchStatus
	findInput ui.Element
	findEdit  *ui.TextInputElement
	findFocus bool
	// status is what its programs say they do (OSC 7501), statusSince
	// when the record most in need of the user last changed, and
	// statusFrom the state that record was in before.
	status      termstatus.ProgramStatus
	observer    *termstatus.Observer
	statusSince time.Time
	statusFrom  termstatus.StatusState
	// name is what the user renamed it to, "" for none, shown over the
	// title its programs give it.
	name string
	// shell is the program of terminalShell its program is, "" for the
	// user's shell, a host's or one in herdr-core.
	shell string
	// started is when its program started, to tell a shell that exits
	// as it starts from one the user ended.
	started time.Time
	// agent is the agent the Sessions view resumed in it, or showed it
	// for, and resumed the key of the session, "" for none.
	agent   agents.Harness
	resumed string
	// sessionTitle is the title of the session resumed in it, which it is
	// called until the agent names it, "" once it did, and program the
	// program of the command that resumed it.
	sessionTitle, program string
	// task marks a terminal started by the project task picker.
	task *taskTerminal
}

type taskTerminal struct {
	argv []string // only needed until the terminal takes its launch options
}

// label is what the terminal is called: the name the user gave it, or
// the title of the session resumed in it, until the agent names it, or
// the title its programs give it.
func (s *session) label() string {
	return cmp.Or(s.name, s.sessionTitle, s.title)
}

// retitle takes a title its programs give the terminal, which is the
// agent's own, ending the session's title, unless it is as a shell names
// a terminal: by a shell, a folder (as "~/src" or "me@host: ~/src"), or
// the command line the shell runs (as "claude --resume …").
func (s *session) retitle(title string) {
	title = s.shellTitle(title)
	s.title = title
	if s.sessionTitle == "" {
		return
	}
	t := strings.TrimSpace(title)
	shellish := t == "" || isShellName(t) || strings.HasPrefix(t, "~") || strings.HasPrefix(t, "/") ||
		(strings.Contains(t, "@") && strings.Contains(t, ":"))
	if !shellish && s.program != "" {
		shellish = strings.HasPrefix(t, s.program) || strings.Contains(t, s.program+" ")
	}
	if !shellish {
		s.sessionTitle = ""
	}
}

// shellTitle is a title as the terminal shows it: on Windows, where the
// console titles a shell by its program's path, as
// "C:\Program Files\WindowsApps\…\pwsh.exe", the shell's name, as "pwsh";
// any other title, and a path with arguments, as it is.
func (s *session) shellTitle(title string) string {
	if hostOS != "windows" || !strings.ContainsAny(title, `/\`) {
		return title
	}
	t := strings.TrimSpace(title)
	// One program's path and nothing after it: ".exe" only at its end.
	if lower := strings.ToLower(t); !strings.HasSuffix(lower, ".exe") || strings.Index(lower, ".exe") != len(lower)-len(".exe") {
		return title
	}
	name := shellBase(t)
	if isShellName(name) || (s.shell != "" && name == shellBase(s.shell)) {
		return name
	}
	return title
}

// termTheme is the terminal's colors for a palette: its background the
// panel's, so that the panel and the editor are of a piece.
func termTheme(p *palette) *terminal.Theme {
	return &terminal.Theme{
		Foreground: p.text, Background: p.panel,
		Cursor: p.accent, Selection: p.selection,
		// The matches of find as the editor's, made opaque.
		Search: p.match.Over(p.panel), SearchText: p.text,
		SearchSelected: p.matchNow.Over(p.panel), SearchSelectedText: p.text,
		Palette: p.ansi,
	}
}

// termThemes are the terminal's colors in a light window and in a dark
// one, for the theme of the settings.
func (a *app) termThemes() (light, dark *terminal.Theme) {
	th := a.settings.Theme
	return termTheme(paletteFor(th, false)), termTheme(paletteFor(th, true))
}

// themeTerminals gives the terminals the colors of the theme, once it or
// the plugins change, as they follow the window's light and dark themselves.
func (a *app) themeTerminals() {
	gen := pluginsGen()
	if a.settings.Theme == a.termTheme && gen == a.termGen {
		return
	}
	a.termTheme, a.termGen = a.settings.Theme, gen
	light, dark := a.termThemes()
	for _, s := range a.terms {
		s.term.SetTheme(light, dark)
	}
}

// workDir is where a terminal starts: the workspace, or the home
// directory.
func (a *app) workDir() string {
	if a.root != "" {
		return a.root
	}
	dir, _ := os.UserHomeDir()
	return dir
}

// startTerminal starts a terminal in dir, nil when it cannot.
func (a *app) startTerminal(dir string) *session {
	s := &session{dir: dir}
	a.offerHC()
	// A shell in herdr-core, of the host in a remote folder as one of hc's
	// machines, starts in the background: the terminal shows meanwhile.
	s.hcStarting = a.hcBackend()
	// Named for its shell: that of terminalShell, which herdr-core leaves
	// for its own, or its host's.
	s.title = shellName()
	if !s.hcStarting {
		s.title = a.localShellName()
	}
	if c := sessionConn(s); c != nil {
		s.title = c.Host
	}
	if a.addTerminal(s) == nil {
		return nil
	}
	if s.hcStarting {
		a.beginWait(s)
		a.hcBegin(s)
	}
	return s
}

// addTerminal starts the program of a terminal, nil when it cannot.
func (a *app) addTerminal(s *session) *session {
	a.nextTerm++
	s.id = a.nextTerm
	term, err := a.spawnTerminal(s, s.dir)
	if err != nil {
		if s.task != nil {
			a.fail(wave2bText().TaskStartFailed, firstLine(err.Error()))
		} else if se := (*shellStartError)(nil); errors.As(err, &se) {
			a.fail("%s", locales.FailStartShell(se.err.Error()))
		} else {
			a.fail("%s", locales.FailStartTerminal(err.Error()))
		}
		return nil
	}
	s.term, s.started = term, time.Now()
	a.terms = append(a.terms, s)
	return s
}

func (a *app) openTaskTerminal(dir, title string, argv []string) {
	s := &session{dir: dir, title: title, task: &taskTerminal{argv: argv}}
	if a.addTerminal(s) == nil {
		return
	}
	s.task.argv = nil
	if a.settings.TerminalLocation == "editor" {
		col := a.fileColumn()
		a.terminalTab(col, col.active+1, s, true)
		return
	}
	a.panelTerm, a.window.PanelOpen = s, true
	a.rememberTabs()
	a.focusTerminal()
}

// launch is what a terminal runs: its program and arguments, nil for
// the user's shell, more of its environment and where it runs, and
// whether that is the program of terminalShell.
type launch struct {
	command, env []string
	dir          string
	own          bool
}

// terminalLaunch is what the terminal s runs in dir: the program of
// terminalShell, or the user's shell; hc attach on a terminal of
// herdr-core; and the shell of the host in a remote folder.
func (a *app) terminalLaunch(s *session, dir string) launch {
	if s.task != nil {
		return launch{command: s.task.argv, dir: dir}
	}
	shell := localShell(a.settings.Prefs)
	l := launch{command: shell, dir: dir, own: shell != nil}
	// Attached to a terminal of herdr-core: hc attach here, which closing
	// the terminal ends alone.
	if s.attach != "" {
		l = launch{command: hcAttach(s.attach, true), env: hcEnv()}
		l.dir, _ = os.UserHomeDir()
	} else if c, rdir, ok := remote.Lookup(dir); ok {
		// In a remote folder, a shell of its host, over the connection.
		l = launch{command: c.TerminalCommand(rdir)}
		l.dir, _ = os.UserHomeDir()
	}
	// In herdr-core, its terminal there.
	if s.hc != "" {
		l.command, l.env, l.own = hcAttach(s.hc, !s.hcNew), hcEnv(), false
	}
	// Its shell still starting in herdr-core: nothing runs here yet.
	if s.hcStarting {
		l.own = false
	}
	return l
}

// spawnTerminal starts the program of a terminal in dir: the shell, of
// the host in a remote folder.
var newTaskTerminal = newObservedTerminal

func (a *app) spawnTerminal(s *session, dir string) (*terminal.Terminal, error) {
	light, dark := a.termThemes()
	l := a.terminalLaunch(s, dir)
	if s.hc != "" {
		s.attached, s.hcNew = time.Now(), false
	}
	// Its shell still starting in herdr-core, nothing yet.
	var conn io.ReadWriteCloser
	if s.hcStarting {
		s.hcWait = newHCWait()
		conn = s.hcWait
	}
	// term is the terminal made, which OnExit tells from one that took
	// its place, and in what its programs last said that waits for the
	// app.
	var term *terminal.Terminal
	var in statusIn
	newTerminal := newObservedTerminal
	if s.task != nil {
		newTerminal = newTaskTerminal
	}
	observer := &termstatus.Observer{OnStatus: func(st termstatus.ProgramStatus) {
		// Publish at most one snapshot per frame, including an agent that
		// issues several reports in one terminal write.
		if in.put(st) {
			a.post(func() {
				if latest, ok := in.take(); ok {
					a.programStatus(s, term, latest)
				}
			})
		}
	}}
	term, err := newTerminal(terminal.Options{
		Command:   l.command,
		Env:       l.env,
		Conn:      conn,
		Dir:       l.dir,
		Font:      termFont(a.settings),
		Theme:     light,
		DarkTheme: dark,
		Cursor:    terminal.CursorBar,
		// Selecting copies, as in Ghostty and iTerm2.
		CopyOnSelect: copyOnSelect(a.prefs().TerminalCopyOnSelect),
		OnTitle: func(title string) {
			if s.task == nil {
				a.post(func() { s.retitle(title) })
			}
		},
		// A terminal of a host gets files and images pasted as copies
		// uploaded to it.
		OnPaste: func(d mtransfer.Data) bool {
			text, _ := d.Read(mtransfer.Text)
			return a.terminalPaste(s, string(text))
		},
		// Local file paths open in the editor; links to a port of a
		// remote host open the port forwarded to it here.
		OpenLink: func(link string) bool { return a.terminalLink(s, link) },
		// The shortcuts of keybindings.json, before the shell, and on
		// Windows and Linux those of Lidelle's it leaves to Lidelle.
		OnKey: func(mods ui.Modifiers, key ui.Key) bool {
			a.keyTerm = s
			st := keymap.Stroke{Mods: mods, Key: key}
			if a.keyStroke(st, placeTerminal) {
				return true
			}
			if hcDetachKey(s, mods, key) {
				return true
			}
			id, ok := a.shellSkip(st)
			if !ok {
				a.seeProgramStatus(s)
			}
			if ok {
				a.post(func() {
					if id == "" {
						a.showTabKey(key)
					} else {
						a.run(id)
					}
				})
			}
			return ok
		},
		// CmdOrCtrl+= and CmdOrCtrl+- scale the whole window: Command on
		// macOS, Control on Windows/Linux. Ignore terminal-local zoom so
		// scrolling with the modifier held cannot change its font size.
		OnZoom: func(terminal.Zoom) bool { return true },
		OnSearch: func(st terminal.SearchStatus) {
			a.post(func() { s.found = st })
		},
		OnExit: func(code int) {
			a.post(func() { a.terminalExited(s, term, code) })
		},
		OnDrop: func(paths []string) bool {
			paths = slices.Clone(paths)
			a.post(func() { a.pastePaths(s, paths) })
			return true
		},
		// A program done in a project out of sight, as a build or an
		// agent, has the rail mark the project's square.
		OnBell: func() {
			a.post(func() { a.alert, a.alertState = locales.BellFrom(s.label()), termstatus.StatusIdle })
		},
		OnNotify: func(title, body string) {
			a.post(func() {
				a.alert, a.alertState = strings.TrimSpace(title+" "+body), termstatus.StatusIdle
				if a.alert == "" {
					a.alert = locales.NotificationFrom(s.label())
				}
			})
		},
	}, observer)
	if err == nil {
		s.observer = observer
	}

	if err != nil && l.own {
		return nil, &shellStartError{shell: l.command[0], err: err}
	}
	s.shell = ""
	if l.own {
		s.shell = l.command[0]
	}
	return term, err
}

// shellStartError is why the program of terminalShell didn't start.
type shellStartError struct {
	shell string
	err   error
}

func (e *shellStartError) Error() string { return e.shell + ": " + e.err.Error() }
func (e *shellStartError) Unwrap() error { return e.err }

// localShell is the program, with its arguments, a new local terminal of
// Lidelle's own runs, as terminalShell and terminalShellArgs choose it: nil
// for the user's shell. Each argument goes to the program as it is,
// never through a shell.
func localShell(p settings.Prefs) []string {
	shell := strings.TrimSpace(p.TerminalShell)
	if shell == "" {
		return nil
	}
	return append([]string{shell}, p.TerminalShellArgs...)
}

// localShellName is the name of the shell a new local terminal runs:
// terminalShell's program's, as "pwsh" or "bash", else shellName.
func (a *app) localShellName() string {
	shell := strings.TrimSpace(a.settings.TerminalShell)
	if shell == "" {
		return shellName()
	}
	return shellBase(shell)
}

// shellBase is the name of the program at path: its last element, and on
// Windows without .exe, in lower case, as shellName names one.
func shellBase(path string) string {
	if i := strings.LastIndexAny(path, `/\`); i >= 0 && (hostOS == "windows" || path[i] == '/') {
		path = path[i+1:]
	}
	if hostOS == "windows" {
		return strings.TrimSuffix(strings.ToLower(path), ".exe")
	}
	return path
}

// newTerminal starts a terminal in the panel and shows it.
func (a *app) newTerminal() { a.newTerminalIn(a.workDir()) }

// newTerminalIn starts a terminal of the panel in dir and shows it.
func (a *app) newTerminalIn(dir string) {
	s := a.startTerminal(dir)
	if s == nil {
		return
	}
	a.panelTerm = s
	a.window.PanelOpen, a.window.TerminalOpen = true, true
	a.rememberTabs()
	a.focusTerminal()
}

// openTerminal starts a terminal in dir where terminalLocation says: in
// the panel, or in a tab of the file column.
func (a *app) openTerminal(dir string) {
	if a.settings.TerminalLocation == "editor" {
		a.newTerminalTab(a.fileColumn(), dir, true)
		return
	}
	a.newTerminalIn(dir)
}

// newTerminalTab starts a terminal in dir in a new tab of a column, after
// the one shown, and reports whether it did.
func (a *app) newTerminalTab(col *column, dir string, focus bool) bool {
	return a.terminalTab(col, col.active+1, a.startTerminal(dir), focus)
}

// terminalTab shows a terminal started in a tab at place at of a column,
// and reports whether there was one.
func (a *app) terminalTab(col *column, at int, s *session, focus bool) bool {
	if s == nil {
		return false
	}
	s.tab = &colTab{term: s}
	at = min(max(at, 0), len(col.tabs))
	at = a.addTab(col, at, s.tab)
	a.activate(col, at, focus)
	return true
}

// lookPath finds a program on the path, as exec.LookPath, which tests
// replace.
var lookPath = exec.LookPath

// shellName is the name of the shell a terminal runs: $SHELL's, and on
// Windows, which has none, the first of those the terminal looks for that
// is there: PowerShell's, then the command prompt.
func shellName() string {
	if hostOS == "windows" {
		for _, name := range []string{"pwsh.exe", "powershell.exe", os.Getenv("COMSPEC"), "cmd.exe"} {
			if _, err := lookPath(name); name != "" && err == nil {
				return strings.TrimSuffix(strings.ToLower(filepath.Base(name)), ".exe")
			}
		}
		return "shell"
	}
	if sh := os.Getenv("SHELL"); sh != "" {
		return filepath.Base(sh)
	}
	return "shell"
}

// shellNames are the shells a terminal may run besides the user's own.
var shellNames = []string{"sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu", "pwsh", "powershell", "cmd"}

// isShellName reports whether a title is a shell's name, as "zsh" or
// "pwsh.exe".
func isShellName(title string) bool {
	name := strings.TrimSuffix(strings.ToLower(title), ".exe")
	return name == shellName() || slices.Contains(shellNames, name)
}

// panelTerms returns the terminals of the panel.
func (a *app) panelTerms() []*session {
	var out []*session
	for _, s := range a.terms {
		if s.tab == nil {
			out = append(out, s)
		}
	}
	return out
}

// leavePanel has the panel show another of its terminals in place of s,
// which goes: the one after it, or the one before the last. The panel
// hides after its last.
func (a *app) leavePanel(s *session) {
	rest := a.panelTerms()
	i := slices.Index(rest, s)
	if i < 0 {
		return
	}
	rest = slices.Delete(rest, i, i+1)
	if a.panelTerm == s {
		a.panelTerm = nil
		if len(rest) > 0 {
			a.panelTerm = rest[min(i, len(rest)-1)]
		}
	}
	if len(rest) == 0 {
		a.window.PanelOpen, a.window.TerminalOpen = false, false
		a.settings.Changed()
	}
}

// removeTerminal drops a terminal whose program ended, or that the user
// killed: its tab closes, or the panel hides after its last.
func (a *app) removeTerminal(s *session) {
	i := slices.Index(a.terms, s)
	if i < 0 {
		return
	}
	focus := s.task == nil
	if s.task != nil {
		focus = s.view.FocusWithin() || s.findInput.Focused()
		if a.keyTerm == s {
			a.keyTerm = nil
		}
	}
	s.term.Close()
	if t := s.tab; t != nil {
		a.terms = slices.Delete(a.terms, i, i+1)
		a.dropTab(t)
		if focus {
			a.focusColumn()
		}
		a.rememberTabs()
		return
	}
	a.leavePanel(s)
	a.terms = slices.Delete(a.terms, i, i+1)
	a.rememberTabs()
	if focus {
		if a.panelTerm == nil {
			a.focusColumn()
		} else {
			a.focusTerminal()
		}
	}
}

// terminalToColumn moves a terminal to a tab at place at of a column,
// from the panel or from another tab.
func (a *app) terminalToColumn(s *session, col *column, at int) {
	if s.tab != nil {
		a.moveTab(s.tab, col, at)
		return
	}
	a.leavePanel(s)
	s.focusNext = true
	s.tab = &colTab{term: s}
	a.addTab(col, at, s.tab)
	if _, i := a.locate(s.tab); i >= 0 {
		a.activate(col, i, true)
	}
}

// terminalToPanel moves a terminal from its tab to the panel, which
// shows it.
func (a *app) terminalToPanel(s *session) {
	t := s.tab
	if t == nil {
		return
	}
	s.tab = nil
	s.focusNext = true
	a.dropTab(t)
	a.panelTerm = s
	a.window.PanelOpen, a.window.TerminalOpen = true, true
	a.rememberTabs()
	a.focusTerminal()
}

func (s *session) focusView() {
	if s.view.Valid() {
		s.view.Focus()
		return
	}
	s.focusNext = true
}

// focusTerminal gives the keyboard to the terminal the panel shows.
func (a *app) focusTerminal() {
	if s := a.panelTerm; s != nil {
		a.cancelEditorFocus()
		s.focusView()
	}
	a.focus = paneTerminal
}

// closeTerminals hangs up every terminal, as the window closes.
func (a *app) closeTerminals() {
	for _, s := range a.terms {
		s.term.Close()
	}
	a.terms, a.panelTerm = nil, nil
}

// hidePanel hides the panel, and gives the keyboard back to the column.
func (a *app) hidePanel() {
	a.window.PanelOpen = false
	a.settings.Changed()
	a.focusColumn()
}

// panelMenu is the menu of the panel's header: where the panel sits,
// and its size.
func (a *app) panelMenu(m *ui.Menu) {
	m.Submenu(locales.MenuPanelPosition(), func(m *ui.Menu) {
		for _, pos := range []struct{ label, id, side string }{
			{locales.PanelBottom(), "", "bottom"},
			{locales.PanelLeft(), "left", "left"},
			{locales.PanelRight(), "right", "right"},
		} {
			m.Item(pos.label).Checked(a.panelSide() == pos.side).OnClick(func() {
				a.setPanelPosition(pos.id)
				a.changed()
			})
		}
	})
	m.Separator()
	label := locales.PanelMaximize()
	if a.panelMax {
		label = locales.PanelRestore()
	}
	m.Item(label).OnClick(func() { a.panelMax = !a.panelMax; a.changed() })
	m.Item(locales.PanelHide()).OnClick(func() { a.hidePanel(); a.changed() })
}

// panel is the terminal panel: a header of its terminals and its tools,
// and the terminal shown. It takes terminal tabs and paths dropped on it.
func (a *app) panel() {
	c := ui.Current()
	if a.panelScroll == nil {
		a.panelScroll = ui.NewScrollState()
	}
	scrollbarH := func() float32 {
		if a.panelScroll.MaxX() > 0.5 {
			return c.Theme().ScrollbarWidth + 6
		}
		return 0
	}
	box := ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.panel }),
	)
	dragged := ui.NewSignal(false)
	box.OnDrop(func(it dragItem, _ ui.Point) {
		switch s := a.panelTerm; {
		case it.tab != nil && it.tab.term != nil && a.owns(it):
			a.terminalToPanel(it.tab.term)
		case it.file != nil && s != nil:
			a.pastePaths(s, it.file.paths())
		case it.link != nil && s != nil && a.owns(it):
			a.pasteLinks(s, it.link)
		}
		a.changed()
	}).OnDragOver(func(it dragItem, over bool) {
		dragged.Set(over && (it.tab != nil && it.tab.term != nil && a.owns(it) ||
			a.panelTerm != nil && (it.file != nil || it.link != nil && a.owns(it))))
	})
	panelSize := box.Size()
	box.Children(func() {
		head := ui.Row().Style(style.Height(func() float32 { return panelHeadH + scrollbarH() }), style.Padding(0, 8, 0, 14), style.Gap(4), style.Align(style.Center))
		head.ContextMenu(a.panelMenu).Children(func() {
			ui.Show(func() bool {
				a.uiChanges()
				width := panelSize.Get().Width
				return a.panelSide() == "bottom" || width == 0 || width >= panelTitleW
			}, func() {
				ui.Column().Style(style.Height(panelHeadH), style.Justify(style.Center),
					style.Dynamic(func() style.Attr { return style.Margin(0, 0, scrollbarH(), 0) }),
				).Children(func() {
					size, spacing := a.pal.titleLook(11, 0.7)
					ui.Text(func() string { a.uiChanges(); return a.pal.title(locales.TabTerminal()) }).Style(
						style.FontSize(size), style.FontWeight(600), style.LetterSpacing(spacing),
						style.TextColor(func() style.Color { a.uiChanges(); return a.pal.text }),
					)
					ui.Box().Style(style.Position(style.Absolute), style.Bottom(0), style.Left(0), style.Right(0), style.Height(1.5),
						style.Background(func() style.Color { a.uiChanges(); return a.pal.accent }),
					)
				})
				ui.Box().Style(style.Width(10))
			})
			ui.ScrollView().Key("terms").TrackScroll(a.panelScroll).Style(
				style.Direction(style.Horizontal), style.Overflow(style.ScrollX), style.Grow(1),
				style.Height(func() float32 { return panelHeadH + scrollbarH() }),
				style.Dynamic(func() style.Attr { return style.Padding(0, 0, scrollbarH(), 0) }),
			).Children(func() {
				ui.Row().Style(style.Gap(2), style.Align(style.Center)).Children(func() {
					ui.For(func() []*session { a.uiChanges(); return a.panelTerms() },
						func(s *session) int { return s.id }, a.panelChip,
					)
				})
			})
			ui.Row().Style(style.Gap(4), style.Align(style.Center),
				style.Dynamic(func() style.Attr { return style.Margin(0, 0, scrollbarH(), 0) }),
			).Children(func() {
				a.iconButton(iconPlus(), a.withKey(locales.CmdViewNewTerminal(), "view.newTerminal"), false).OnClick(func() { a.newTerminal(); a.changed() })
				ui.Show(func() bool { a.uiChanges(); return a.panelTerm != nil }, func() {
					a.iconButton(iconToEditor(), locales.TermMoveToEditor(), false).OnClick(func() {
						if s := a.panelTerm; s != nil {
							a.terminalToColumn(s, a.column(), a.column().active+1)
							a.changed()
						}
					})
					a.iconButton(iconTrash(), locales.TermKill(), false).OnClick(func() {
						if s := a.panelTerm; s != nil {
							a.killTerminalAsking(s)
							a.changed()
						}
					})
				})
				ui.Show(func() bool { a.uiChanges(); return a.panelMax }, func() {
					a.panelMaxButton(iconMinimize(), locales.PanelRestore())
				}, func() { a.panelMaxButton(iconMaximize(), locales.PanelMaximize()) })
				a.iconButton(iconX(), locales.PanelHide(), false).OnClick(func() { a.hidePanel(); a.changed() })
			})
		})
		filesOver := ui.NewSignal(false)
		term := ui.Box().Style(style.Grow(1), style.MinHeight(0))
		term.OnFileDragOver(filesOver.Set).OnFileDrop(func(paths []string) {
			if s := a.panelTerm; s != nil {
				a.pastePaths(s, paths)
			}
		})
		term.Children(func() {
			ui.Show(func() bool { a.uiChanges(); return a.panelTerm == nil }, func() {
				ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center)).Children(func() {
					ui.Button(locales.CmdViewNewTerminal()).OnClick(func() { a.newTerminal(); a.changed() })
				})
			})
			ui.For(func() []*session {
				a.uiChanges()
				if a.panelTerm == nil {
					return nil
				}
				return []*session{a.panelTerm}
			}, func(s *session) *session { return s }, a.terminalView)
			ui.Show(func() bool { return dragged.Get() || filesOver.Get() }, a.dropMark)
		})
	})
}

func (a *app) panelMaxButton(icon *ui.SVG, label string) {
	a.iconButton(icon, label, false).OnClick(func() { a.panelMax = !a.panelMax; a.changed() })
}

func (a *app) panelChip(s *session) {
	hover := ui.NewSignal(false)
	chip := ui.ButtonBase().Key(s.id).Style(
		style.Padding(3, 8), style.Gap(6), style.Radius(5), style.Align(style.Center), tabMotion,
		style.Background(func() style.Color {
			a.uiChanges()
			if s == a.panelTerm {
				return a.pal.active
			}
			if hover.Get() {
				return a.pal.hover
			}
			return style.Transparent
		}),
	).Label(func() string { a.uiChanges(); return s.label() }).Drag(dragItem{term: s}).OnHover(hover.Set)
	chip.OnDragging(func(over bool) { a.dragging = over; a.changed() })
	chip.Children(func() {
		ui.Dynamic(func() {
			a.uiChanges()
			p := a.pal
			under := p.panel
			if s == a.panelTerm {
				under = p.active.Over(p.panel)
			} else if hover.Get() {
				under = p.hover.Over(p.panel)
			}
			a.termIcon(s, 12, p.muted, under)
		})
		ui.Text(func() string {
			a.uiChanges()
			return fmt.Sprintf("%d: %s", slices.Index(a.panelTerms(), s)+1, s.label())
		}).Style(style.FontSize(12), style.SingleLine(true), style.MaxWidth(180), style.TextColor(func() style.Color {
			a.uiChanges()
			if s == a.panelTerm {
				return a.pal.text
			}
			return a.pal.muted
		}))
	})
	chip.OnClick(func() { a.panelTerm = s; a.focusTerminal(); a.changed() })
	chip.ContextMenu(func(m *ui.Menu) {
		m.Item(locales.TermMoveLockedRight()).OnClick(func() { a.terminalToLockedRight(s); a.changed() })
		m.Item(locales.TermMoveEditorArea()).OnClick(func() { a.terminalToColumn(s, a.column(), a.column().active+1); a.changed() })
		m.Item(locales.TermRename()).OnClick(func() { a.askRenameTerminal(s); a.changed() })
		a.hcMenu(m, s)
		m.Item(locales.TermKill()).OnClick(func() { a.killTerminalAsking(s); a.changed() })
	})
}

// terminalView retains the terminal renderer through model updates and
// replaces it when a new process takes over the session after a reconnect.
func (a *app) terminalView(s *session) {
	ui.Box().Style(style.Width(style.Fill), style.Height(style.Fill), style.Padding(2, 4, 4, 14),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.panel }),
	).Children(func() {
		ui.For(func() []*terminal.Terminal {
			a.uiChanges()
			if s.term == nil {
				return nil
			}
			return []*terminal.Terminal{s.term}
		}, func(t *terminal.Terminal) *terminal.Terminal { return t }, func(t *terminal.Terminal) {
			terminalView := terminal.View(t).Key(s.id).Ref(&s.view).Style(
				style.Width(style.Fill), style.Height(style.Fill),
				style.Opacity(func() float32 {
					a.uiChanges()
					if s.lost || s.hcStarting {
						return 0.55
					}
					return 1
				}),
				ui.Animate(&ui.Transition{Animation: motionAnimation(220 * time.Millisecond)}),
			)
			ui.Watch(terminalView.Focused, func(_, _ bool) { a.invalidate() })
			if s.focusNext {
				s.focusNext = false
				terminalView.AutoFocus()
			}
			ui.OnCleanup(func() {
				if s.term != t && terminalView.Focused() {
					s.focusNext = true
				}
			})
		})
		a.waitPill(s)
		a.terminalPrompt(s)
		a.termFindView(s)
	})
}

// termFont is the terminals' font: the settings' own for the terminal,
// else the code's, a little smaller.
func termFont(s *settings.Settings) terminal.Font {
	f := terminal.Font{Family: s.TerminalFontFamily, Size: s.TerminalFontSize, Weight: s.FontWeight, Features: s.FontFeatures}
	if strings.TrimSpace(f.Family) == "" {
		f.Family = s.FontFamily
	}
	f.Family = monoFallback(f.Family)
	if f.Size == 0 {
		f.Size = max(s.FontSize-0.5, 9)
	}
	return f
}

// fontTerminals gives the terminals the font of the settings, once it
// changes.
func (a *app) fontTerminals() {
	f := termFont(a.settings)
	if sameTermFont(f, a.termFont) {
		return
	}
	a.termFont = f
	for _, s := range a.terms {
		s.term.SetFont(f)
	}
}

// copyTerminals has the terminals copy what is selected, or not, as the
// settings say, once they change.
func (a *app) copyTerminals() {
	on := a.prefs().TerminalCopyOnSelect
	if on == a.termCopy {
		return
	}
	a.termCopy = on
	for _, s := range a.terms {
		s.term.SetCopyOnSelect(copyOnSelect(on))
	}
}

// copyOnSelect is where the terminal copies a selection when the setting
// is on or off.
func copyOnSelect(on bool) terminal.CopyOnSelect {
	if on {
		return terminal.CopyOnSelectClipboard
	}
	return terminal.CopyOnSelectNone
}

func sameTermFont(a, b terminal.Font) bool {
	return a.Family == b.Family && a.Size == b.Size && a.Weight == b.Weight && slices.Equal(a.Features, b.Features)
}
