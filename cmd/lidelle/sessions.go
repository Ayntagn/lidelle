package main

import (
	"cmp"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/agents"
	"lidelle/internal/bg"
	"lidelle/internal/remote"
	"lidelle/internal/settings"
	"lidelle/internal/termstatus"
	"lidelle/locales"
)

// The Sessions view lists the sessions of the coding agents on this
// machine, Claude Code of each of its config folders, Qoder, Codex, Grok
// and those plugins add (pluginagents.go), the one used last first: of the window's folder, or of every
// folder. A query narrows them by title, first prompt, folder, agent or
// id, its words marked where a row shows them, each row marked with its
// agent's icon, and Enter resumes one in a terminal of its folder, in a tab
// of the column that has the keyboard, titled after the session until the
// agent names it. A row drags the file of its transcript, to a column or
// a terminal, as a file of the explorer. A session that runs, in a
// terminal of herdr-core or here, says what it does, as its agent says
// it (OSC 7501), and resuming it shows that terminal, in a tab.

// agentScanner reads the sessions for every window, and keeps what it
// read of each file.
var agentScanner = agents.NewScanner()

// sessionsEvery is how often the sessions are read again while the view
// shows, and sessionsLiveEvery what runs.
const (
	sessionsEvery     = 5 * time.Second
	sessionsLiveEvery = 3 * time.Second
)

// sessionsState is the Sessions view: its query, which folders, the
// sessions read and those that run in herdr-core.
type sessionsState struct {
	query      string
	focusQuery bool
	// all lists the sessions of every folder rather than the window's:
	// 1 for every folder, 0 for the window's, as a segmented control has
	// it.
	all int
	// archived shows the sessions archived, which the list leaves out
	// otherwise.
	archived bool
	input    ui.Element
	list     *ui.ListElement[sessionLine, string]
	row      int
	// rowKey is the key of the session chosen, which the choice stays on
	// as the sessions are read again and move.
	rowKey string
	// selection are the sessions Shift and Cmd choose with it, by their
	// keys, none for the session chosen alone; anchor is the one Shift
	// chooses from, and cursor the choice they were chosen with, which,
	// moved otherwise, lets them go.
	selection      *ui.Set[string]
	anchor, cursor string
	// glide is the choice's background on its way from the row it was on,
	// and listH how tall the list was, a page for Page Up and Page Down.
	glide choiceGlide
	listH float32
	// endKey is Home or End, which the query took from its caret since the
	// last frame, for the choice; 0 for none.
	endKey ui.Key

	read bg.Poller[string]
	// readAgain has the sessions read again once the reading going ends,
	// as the agents changed meanwhile.
	readAgain bool
	sessions  []agents.Session
	loaded    bool
	// version counts the sessions read, and rows are the sessions shown
	// as of rowsKey.
	version int
	rows    []agents.Session
	rowsKey sessionsKey
	// texts are what the query looks in of each session, as of the
	// reading textsVersion, made once for it rather than for each key.
	texts        []string
	textsVersion int
	// lines are the rows under the heads of their days, as of linesKey
	// and the day linesDay.
	lines    []sessionLine
	linesKey sessionsKey
	linesDay time.Time
	// linesGen counts the lines made. shown are those the list shows, as
	// of shownGen: the lines, with those a reading dropped in their places
	// as they go, the first of them gone at goneEnd.
	linesGen int
	shown    []sessionLine
	shownGen int
	goneEnd  time.Time
	// skeleton is set while the view shows the shapes of rows, as the
	// sessions are read, and shownAt when the rows took their place.
	skeleton bool
	shownAt  time.Time
	// appear has the rows that come with a reading fade in, as of the
	// rows of appearKey.
	appear    appearing
	appearKey sessionsKey
	// looks are what the rows show of their sessions, by key, and words
	// the query's, as of looksKey.
	looks    map[string]*sessionLook
	words    []string
	looksKey lookKey
	// goneLooks are the looks of the reading before, for the rows it
	// dropped as they go.
	goneLooks map[string]*sessionLook

	// running are the sessions that run, by liveKey: those hc says run in
	// herdr-core, hcRunning, those hc only says an agent of runs, hcLoose,
	// and those the terminals here run, placed in the sessions read.
	live      bg.Poller[string]
	running   map[string]hcAgent
	hcRunning map[string]hcAgent
	hcLoose   []hcAgent
	liveSeen  bool
	// agentSince is when each agent that runs, by agentKey, was first
	// seen to, those of the first reading at zero, as they may run from
	// before the window.
	agentSince map[string]time.Time
	// liveSince is when each session that runs, by liveKey, took the
	// state hc says it is in, which its dot calls out for a while.
	liveSince map[string]time.Time
	// open are the terminals of every project that show a session, by
	// liveKey: one it was resumed in, or one its agent runs in.
	open map[string]openTerm
	// reveal is the key of the session another project showed the
	// terminal of here, which the choice goes to, and the list shows,
	// once it lists it; revealVersion the reading it was asked in.
	reveal        string
	revealVersion int
}

// openTerm is a terminal of a project that shows a session.
type openTerm struct {
	owner *app
	t     *session
}

// sessionsKey is what the sessions shown depend on.
type sessionsKey struct {
	query, root   string
	all, archived bool
	version       int
	// archiveGen is the count of the changes of the sessions archived.
	archiveGen uint64
}

// agentEnv is where the agents keep their sessions.
func (a *app) agentEnv() *agents.Env {
	home, _ := os.UserHomeDir()
	return &agents.Env{Home: home, ConfigDir: os.Getenv("CLAUDE_CONFIG_DIR"), ClaudeDirs: a.prefs().AgentSessionsClaudeDirs}
}

// readSessions reads the sessions again, in the background, once they
// are due, and what runs in herdr-core while the terminal backend is hc.
func (a *app) readSessions() {
	st := &a.sessions
	if st.read.Start("", sessionsEvery) {
		e := a.agentEnv()
		bg.Go(func() {
			ss := agentScanner.Scan(e)
			a.post(func() {
				if !st.read.Done("") {
					return
				}
				st.sessions, st.loaded = ss, true
				st.version++
				a.placeLive(time.Now())
				st.read.Keep("", sessionsEvery, a.invalidate)
				if st.readAgain {
					st.readAgain = false
					st.read.Expire()
				}
			})
		})
	}
	if st.live.Start("", sessionsLiveEvery) {
		hc := a.hcBackend()
		roots := a.agentEnv().ClaudeRoots()
		bg.Go(func() {
			var running map[string]hcAgent
			var loose []hcAgent
			if hc {
				running, loose = hcAgents(roots)
			}
			a.post(func() {
				if !st.live.Done("") {
					return
				}
				st.hcRunning, st.hcLoose, st.liveSeen = running, loose, true
				a.placeLive(time.Now())
				st.live.Keep("", sessionsLiveEvery, a.invalidate)
			})
		})
	}
}

// placeLive finds again, at now, the sessions that run: those hc names,
// those terminals here resumed, and, for the agents that run but name
// none, the newest of their agent and folder.
func (a *app) placeLive(now time.Time) {
	st := &a.sessions
	running := maps.Clone(st.hcRunning)
	if running == nil {
		running = map[string]hcAgent{}
	}
	loose := slices.Clone(st.hcLoose)
	locals := a.localAgents()
	since := make(map[string]time.Time, len(loose)+len(locals))
	first := st.agentSince == nil
	for _, ag := range append(slices.Clone(loose), locals...) {
		k := ag.agentKey()
		if was, ok := st.agentSince[k]; ok || first {
			since[k] = was
		} else {
			since[k] = now
		}
	}
	// Until hc is first read, every agent may run from before the window.
	if st.liveSeen {
		st.agentSince = since
	}
	for i := range loose {
		loose[i].since = since[loose[i].agentKey()]
	}
	for _, ag := range locals {
		ag.since = since[ag.agentKey()]
		if ag.term.resumed == "" {
			loose = append(loose, ag)
			continue
		}
		for _, s := range st.sessions {
			if s.Key() == ag.term.resumed {
				running[liveKey(s.Harness, s.ID)] = ag
				break
			}
		}
	}
	running = placeLoose(running, loose, st.sessions)
	st.noteLive(running, now)
	st.running = running
	st.open = a.openTerms(running)
}

// projects are the projects of every window, this one among them.
func (a *app) projects() []*app {
	if ps := a.host.everyProject(); len(ps) > 0 {
		return ps
	}
	return []*app{a}
}

// openTerms are the terminals of every project that show the sessions
// read: those that resumed one, and those an agent of running runs in.
func (a *app) openTerms(running map[string]hcAgent) map[string]openTerm {
	open := map[string]openTerm{}
	var resumed map[string]openTerm
	for _, p := range a.projects() {
		for _, t := range p.terms {
			for k, ag := range running {
				if ag.term == t || ag.term == nil && ag.addr != "" && t.hc == ag.addr {
					open[k] = openTerm{p, t}
				}
			}
			if t.resumed != "" {
				if resumed == nil {
					resumed = map[string]openTerm{}
				}
				resumed[t.resumed] = openTerm{p, t}
			}
		}
	}
	if resumed != nil {
		for _, s := range a.sessions.sessions {
			k := liveKey(s.Harness, s.ID)
			if o, ok := resumed[s.Key()]; ok && open[k].t == nil {
				open[k] = o
			}
		}
	}
	return open
}

// showOpen shows the terminal o of a project, in front, with the
// keyboard in it, and reports whether it is open still. The project's
// Sessions view chooses the session of key, which the terminal shows.
func (a *app) showOpen(o openTerm, key string) bool {
	if o.owner == nil || !slices.Contains(o.owner.terms, o.t) {
		return false
	}
	if o.owner == a {
		a.terminalInColumn(o.t, false)
		return true
	}
	o.owner.sessions.chooseSession(key)
	a.host.showApp(o.owner)
	o.owner.post(func() { o.owner.terminalInColumn(o.t, false) })
	return true
}

// localAgents are the agents that say what they do (OSC 7501) in the
// terminals that run in every project, in their folders.
func (a *app) localAgents() []hcAgent {
	var out []hcAgent
	for _, p := range a.projects() {
		out = append(out, p.ownAgents()...)
	}
	return out
}

// ownAgents are the agents that say what they do in the terminals of
// the project.
func (a *app) ownAgents() []hcAgent {
	var out []hcAgent
	for _, t := range a.terms {
		if t.hc != "" || t.attach != "" {
			continue
		}
		r, ok := t.status.Top()
		if !ok {
			continue
		}
		h, ok := agents.HarnessOfApp(r.App)
		if !ok {
			continue
		}
		dir := t.dir
		if t.term != nil {
			dir = shellDir(t.dir, t.term.Dir())
		}
		out = append(out, hcAgent{cwd: dir, harness: h, state: r.State, term: t, owner: a})
	}
	return out
}

// readSessionsNow has the sessions read again at once, as the agents
// change: after the reading going, if one is.
func (a *app) readSessionsNow() {
	st := &a.sessions
	if st.read.Running() {
		st.readAgain = true
	} else {
		st.read.Expire()
	}
	a.invalidate()
}

// noteLive notes, at now, when each session of running took its state:
// one that starts or changes its state takes it now, one that stopped is
// forgotten.
func (st *sessionsState) noteLive(running map[string]hcAgent, now time.Time) {
	since := make(map[string]time.Time, len(running))
	for k, ag := range running {
		if was, ok := st.running[k]; ok && was.state == ag.state && !st.liveSince[k].IsZero() {
			since[k] = st.liveSince[k]
		} else {
			since[k] = now
		}
	}
	st.liveSince = since
}

// sessionRows are the sessions the view shows: of the window's folder or
// of every folder, that match the query, and are archived as the view
// shows those archived or not.
func (a *app) sessionRows() []agents.Session {
	st := &a.sessions
	all := st.all == 1 || a.root == ""
	k := sessionsKey{query: st.query, root: a.root, all: all, archived: st.archived, version: st.version, archiveGen: a.settings.ArchiveGen()}
	if k == st.rowsKey && st.rows != nil {
		return st.rows
	}
	words := strings.Fields(strings.ToLower(st.query))
	if len(words) > 0 && (st.texts == nil || st.textsVersion != st.version) {
		st.texts = make([]string, len(st.sessions))
		for i, s := range st.sessions {
			st.texts[i] = s.Text()
		}
		st.textsVersion = st.version
	}
	rows := []agents.Session{}
	for i, s := range st.sessions {
		if (all || s.In(a.root)) && a.settings.IsArchived(sessionRef(s)) == st.archived &&
			(len(words) == 0 || agents.HasWords(st.texts[i], words)) {
			rows = append(rows, s)
		}
	}
	st.rows, st.rowsKey = rows, k
	return rows
}

// sessionDay is how long ago a session was used last, by the days of
// the calendar, as the view heads its rows.
type sessionDay int

const (
	sessionsToday sessionDay = iota
	sessionsYesterday
	sessionsWeek
	sessionsOlder
)

// name is the head of the rows of the day.
func (d sessionDay) name() string {
	switch d {
	case sessionsToday:
		return locales.SessionsToday()
	case sessionsYesterday:
		return locales.SessionsYesterday()
	case sessionsWeek:
		return locales.SessionsPreviousWeek()
	}
	return locales.SessionsOlder()
}

// dayOf is the day of a session used last at t, as of today, the
// midnight that started it.
func dayOf(t, today time.Time) sessionDay {
	switch {
	case !t.Before(today):
		return sessionsToday
	case !t.Before(today.AddDate(0, 0, -1)):
		return sessionsYesterday
	case !t.Before(today.AddDate(0, 0, -6)):
		return sessionsWeek
	}
	return sessionsOlder
}

// sessionLine is a row of the list: the head of a day, with how many
// sessions it has, or a session.
type sessionLine struct {
	head  bool
	day   sessionDay
	count int
	s     agents.Session
	// id is the line's key, made once as the lines are.
	id string
	// gone is when a reading dropped the line, which then closes its place
	// as it fades out; zero for a line that stays.
	gone time.Time
}

// session reports whether the line is a session's that stays, which the
// choice can rest on.
func (l sessionLine) session() bool { return !l.head && l.gone.IsZero() }

// key is the line's in the list.
func (l sessionLine) key() string {
	switch {
	case l.id != "":
		return l.id
	case l.head:
		return "\x01" + strconv.Itoa(int(l.day))
	}
	return l.s.Key()
}

// sessionLines are rows under the heads of the days they were used last,
// as of now.
func (a *app) sessionLines(rows []agents.Session, now time.Time) []sessionLine {
	st := &a.sessions
	y, m, d := now.Local().Date()
	today := time.Date(y, m, d, 0, 0, 0, 0, now.Local().Location())
	if st.lines != nil && st.linesKey == st.rowsKey && st.linesDay.Equal(today) {
		return st.lines
	}
	lines := make([]sessionLine, 0, len(rows)+4)
	head := -1
	for _, s := range rows {
		day := dayOf(s.Updated, today)
		if head < 0 || lines[head].day != day {
			head = len(lines)
			lines = append(lines, sessionLine{head: true, day: day})
			lines[head].id = lines[head].key()
		}
		lines[head].count++
		lines = append(lines, sessionLine{day: day, s: s, id: s.Key()})
	}
	st.lines, st.linesKey, st.linesDay = lines, st.rowsKey, today
	st.linesGen++
	return lines
}

// sessionAt is the session row of lines nearest i, at or after it, else
// before it, and -1 for none.
func sessionAt(lines []sessionLine, i int) int {
	i = min(max(i, 0), len(lines)-1)
	for j := i; j < len(lines); j++ {
		if lines[j].session() {
			return j
		}
	}
	for j := i - 1; j >= 0; j-- {
		if lines[j].session() {
			return j
		}
	}
	return -1
}

// sessionStep is the session row of lines after i, or before it for a
// negative d, past the heads; i itself at the end.
func sessionStep(lines []sessionLine, i, d int) int {
	for j := i + d; j >= 0 && j < len(lines); j += d {
		if lines[j].session() {
			return j
		}
	}
	return i
}

// chooseSession has the view choose the session of key, and show it, as
// soon as it lists it, rather than the one chosen when it last showed.
func (st *sessionsState) chooseSession(key string) {
	st.reveal, st.revealVersion = key, st.version
	st.selectedRows().Clear()
	st.anchor, st.cursor = "", ""
}

// revealChoice puts the choice on the session another project showed the
// terminal of, at once, and scrolls the list to it. A query that hides it
// is cleared. One no reading since lists is let go.
func (a *app) revealChoice(lines []sessionLine) {
	st := &a.sessions
	k := st.reveal
	if i := slices.IndexFunc(lines, func(l sessionLine) bool { return l.session() && l.key() == k }); i >= 0 {
		st.row, st.rowKey, st.reveal = i, k, ""
		// It shows there, rather than gliding from the row chosen before.
		st.glide.key = ""
		st.showChoice(lines, 0)
		return
	}
	read := slices.ContainsFunc(st.sessions, func(s agents.Session) bool { return s.Key() == k })
	switch {
	case read && a.settings.IsArchived(sessionRefOfKey(k)) != st.archived:
		// The other list has it: this one never will.
		st.reveal = ""
	case read && st.query != "":
		st.query = ""
		a.invalidate()
	case !read && st.loaded && st.version > st.revealVersion:
		st.reveal = ""
	}
}

// keepChoice returns the lines the list shows, those a reading dropped
// among them as they go, and keeps the choice on the session it was on
// as they change, or on the session nearest its row once that one is
// gone. It notes which rows came with a reading, to fade them in.
func (a *app) keepChoice(lines []sessionLine, now time.Time) []sessionLine {
	st := &a.sessions
	fresh := false
	if st.appearKey != st.rowsKey {
		k, was := st.rowsKey, st.appearKey
		fresh = k.query != was.query || k.root != was.root || k.all != was.all || k.archived != was.archived
		if fresh {
			st.selectedRows().Clear()
		}
		st.appear.note(len(lines), func(i int) string { return lines[i].key() }, now, fresh)
		st.appearKey = k
		if !fresh {
			// A row that comes back as it goes comes on from where it was.
			for _, l := range st.shown {
				if !l.gone.IsZero() {
					st.appear.resume(l.key(), st.lineShown(l, now), now)
				}
			}
		}
	}
	if st.shown == nil || st.shownGen != st.linesGen || (!st.goneEnd.IsZero() && !now.Before(st.goneEnd)) {
		// Those of another query or folder don't go: the list shows
		// other rows.
		was := st.shown
		if fresh {
			was = nil
		}
		st.shown, st.goneEnd = leaveLines(was, lines, now)
		st.shownGen = st.linesGen
	}
	lines = st.shown
	if st.reveal != "" {
		a.revealChoice(lines)
	}
	if len(lines) == 0 {
		return lines
	}
	if st.rowKey != "" && (st.row < 0 || st.row >= len(lines) || lines[st.row].key() != st.rowKey) {
		for i, l := range lines {
			if l.key() == st.rowKey {
				st.row = i
				break
			}
		}
	}
	st.row = sessionAt(lines, max(st.row, 0))
	st.noteChoice(lines)
	st.keepSelection(lines)
	return lines
}

// keepSelection lets go of the sessions chosen that lines no longer
// list, and of them all once the choice moved off the session they were
// chosen with, as a plain click or key moves it.
func (st *sessionsState) keepSelection(lines []sessionLine) {
	if st.selectedRows().Len() == 0 {
		return
	}
	if st.rowKey != st.cursor {
		st.selectedRows().Clear()
		return
	}
	listed := make(map[string]bool, len(lines))
	for _, l := range lines {
		if l.session() {
			listed[l.key()] = true
		}
	}
	for _, k := range st.selectedRows().PeekKeys() {
		if !listed[k] {
			st.selectedRows().Delete(k)
		}
	}
}

// selectSessionRow chooses row i of lines as a click or a key with mods
// does: with Shift, the sessions from the anchor to it; with Cmd, it as
// well as those chosen, or no longer; else it alone. Shift and Cmd put
// the choice there at once, rather than gliding over the rows between.
func (a *app) selectSessionRow(lines []sessionLine, i int, mods ui.Modifiers) {
	st := &a.sessions
	if i < 0 || i >= len(lines) || !lines[i].session() {
		return
	}
	k := lines[i].key()
	anchor := -1
	if st.selectedRows().Len() > 0 {
		for j, l := range lines {
			if l.key() == st.anchor && l.session() {
				anchor = j
				break
			}
		}
	}
	if anchor < 0 && st.row >= 0 && st.row < len(lines) && lines[st.row].session() {
		anchor = st.row
	}
	switch {
	case mods&ui.Shift != 0 && anchor >= 0:
		st.selectedRows().Clear()
		for j := min(anchor, i); j <= max(anchor, i); j++ {
			if lines[j].session() {
				st.selectedRows().Add(lines[j].key())
			}
		}
		st.anchor = lines[anchor].key()
	case mods&ui.Cmd != 0:
		if st.selectedRows().Len() == 0 && anchor >= 0 {
			st.selectedRows().Add(lines[anchor].key())
		}
		if st.selectedRows().Has(k) {
			st.selectedRows().Delete(k)
		} else {
			st.selectedRows().Add(k)
		}
		st.anchor = k
	default:
		st.selectedRows().Clear()
		st.anchor = k
	}
	if mods&(ui.Shift|ui.Cmd) != 0 {
		st.glide.key = ""
	}
	st.reveal = ""
	st.row = i
	st.noteChoice(lines)
	st.cursor = st.rowKey
}

// selectAllSessions chooses every session of lines, the choice staying
// where it is.
func (a *app) selectAllSessions(lines []sessionLine) {
	st := &a.sessions
	st.selectedRows().Clear()
	for _, l := range lines {
		if l.session() {
			st.selectedRows().Add(l.key())
		}
	}
	st.cursor = st.rowKey
	if st.selectedRows().Len() > 0 && st.anchor == "" {
		st.anchor = st.rowKey
	}
}

// pickedSessions are the sessions of lines chosen with l, in their order,
// when l is one of several chosen, and else l's alone.
func (st *sessionsState) pickedSessions(lines []sessionLine, l sessionLine) []agents.Session {
	if st.selectedRows().Len() < 2 || !st.selectedRows().Has(l.key()) {
		return []agents.Session{l.s}
	}
	var out []agents.Session
	for _, m := range lines {
		if m.session() && st.selectedRows().Has(m.key()) {
			out = append(out, m.s)
		}
	}
	return out
}

// leaveLines are lines with those of was they don't have among them as
// they go: each after the line before it that stays, gone from now unless
// it went before, and left out once gone for motionLeave. end is when the
// first of those among them is, zero for none.
func leaveLines(was, lines []sessionLine, now time.Time) (out []sessionLine, end time.Time) {
	if len(was) == 0 {
		return lines, time.Time{}
	}
	has := make(map[string]bool, len(lines))
	for _, l := range lines {
		has[l.key()] = true
	}
	var after map[string][]sessionLine
	n, prev := 0, ""
	for _, l := range was {
		k := l.key()
		if has[k] {
			prev = k
			continue
		}
		if l.gone.IsZero() {
			l.gone = now
		}
		until := l.gone.Add(motionLeave)
		if !now.Before(until) {
			continue
		}
		if end.IsZero() || until.Before(end) {
			end = until
		}
		if after == nil {
			after = map[string][]sessionLine{}
		}
		after[prev] = append(after[prev], l)
		n++
	}
	if n == 0 {
		return lines, time.Time{}
	}
	out = make([]sessionLine, 0, len(lines)+n)
	out = append(out, after[""]...)
	for _, l := range lines {
		out = append(out, l)
		out = append(out, after[l.key()]...)
	}
	return out, end
}

// lineShown is how far in a line is at now: from 0 to 1 as it comes with
// a reading, and back to 0 as it goes.
func (st *sessionsState) lineShown(l sessionLine, now time.Time) float32 {
	if !l.gone.IsZero() {
		return 1 - ui.EaseOut(min(float32(now.Sub(l.gone))/float32(motionLeave), 1))
	}
	return st.appear.shown(l.key(), now)
}

// openShut has the row of line l open as far as it shows at now, of
// height h: it fades, and grows or shrinks to its height, which moves
// the rows under it along; with less motion, it only fades.
func (a *app) openShut(row ui.Element, l sessionLine, height float32, now time.Time) {
	k := a.sessions.lineShown(l, now)
	if k >= 1 && l.gone.IsZero() {
		return
	}
	end, duration := float32(1), motionShow
	if !l.gone.IsZero() {
		end, duration = 0, motionLeave
	}
	reveal := ui.Keyframes([]ui.Keyframe{{Value: k}, {At: duration, Value: end, Ease: ui.EaseOut}})
	row.Style(ui.LiveOpacity(reveal))
	if !ui.Current().Preferences().ReduceMotion {
		row.Style(style.Height(func() float32 { return height * reveal.Get() }), style.Overflow(style.Clip))
	}
}

// sessionKeys moves the choice among rows by the keys shortcut reports:
// Page Up and Page Down by a page, and from the query, Up and Down by a
// row, and Home and End (with Ctrl but on macOS, where they move no
// caret) to the first and the last.
func (a *app) sessionKeys(rows []sessionLine, shortcut func(ui.Modifiers, ui.Key) bool, query bool) {
	st := &a.sessions
	if len(rows) == 0 {
		return
	}
	end := st.endKey
	st.endKey = 0
	to, d := -1, 0
	switch {
	case shortcut(0, ui.KeyPageDown):
		to, d = a.sessionPage(rows, st.row, 1), 1
	case shortcut(0, ui.KeyPageUp):
		to, d = a.sessionPage(rows, st.row, -1), -1
	case !query:
	case shortcut(0, ui.KeyDown):
		to, d = sessionStep(rows, st.row, 1), 1
	case shortcut(0, ui.KeyUp):
		to, d = sessionStep(rows, st.row, -1), -1
	case end == ui.KeyHome:
		to, d = sessionAt(rows, 0), -1
	case end == ui.KeyEnd:
		to, d = sessionStep(rows, len(rows), -1), 1
	}
	if to < 0 || to >= len(rows) {
		return
	}
	st.row = to
	st.noteChoice(rows)
	st.showChoice(rows, d)
}

// endsMods are the modifiers with which Home and End in the query move the
// choice: none on macOS, where they move no caret in a field of its own,
// else Ctrl, as Home and End alone move the caret.
func endsMods() ui.Modifiers {
	if runtime.GOOS == "darwin" {
		return 0
	}
	return ui.Ctrl
}

// sessionPage is the session row of lines a page after i, or before it
// for a negative d: the last a list as tall as the last frame's shows
// whole below its pinned head, from i; the next one at least.
func (a *app) sessionPage(lines []sessionLine, i, d int) int {
	view := a.sessions.listH
	if view <= 0 {
		view = 10 * sessionRowH
	}
	view -= sessionsHeadH
	to, y := i, float32(0)
	for j := i + d; j >= 0 && j < len(lines); j += d {
		if y += a.lineH(lines[j]) + sessionRowGap; y > view && to != i {
			break
		}
		if lines[j].session() {
			to = j
		}
	}
	return to
}

// showChoice scrolls the list as little as shows the row chosen, and the
// line past it in d, so that the next the keys go to shows, and the head
// pinned at the top never hides it.
func (st *sessionsState) selectedRows() *ui.Set[string] {
	if st.selection == nil {
		st.selection = ui.NewSet[string]()
	}
	return st.selection
}

func (st *sessionsState) showChoice(lines []sessionLine, d int) {
	i := st.row
	if j := i + d; d != 0 && j >= 0 && j < len(lines) {
		i = j
	}
	if st.list != nil && i >= 0 {
		st.list.ScrollTo(i, 0)
	}
}

// skipGone moves the choice the list's keys put on a row that goes past
// it, on from pre, where it was, rather than letting it rest there a frame
// and come back.
func (a *app) skipGone(lines []sessionLine, pre int) {
	st := &a.sessions
	if st.row == pre || st.row < 0 || st.row >= len(lines) || lines[st.row].session() {
		return
	}
	j := sessionStep(lines, st.row, cmp.Compare(st.row, pre))
	if j == st.row {
		j = pre
	}
	st.row = j
	st.noteChoice(lines)
}

// lineH is the height of the row of line l, as it stays.
func (a *app) lineH(l sessionLine) float32 {
	switch {
	case l.head:
		return sessionsHeadH
	case a.sessionLook(l).why != nil:
		return sessionRowH + sessionWhyH
	}
	return sessionRowH
}

// choiceGlideSpan is how many lines apart the choice glides between two
// rows at most; further, as Page Down takes it, it shows there at once.
const choiceGlideSpan = 3

// choiceGlide is the background of the choice as it glides to the row of
// key, at row, from y above it (below, for a negative y) at at.
type choiceGlide struct {
	key string
	row int
	y   float32
	at  time.Time
}

// glideTo is how far from row i of lines the choice's background shows at
// now, and how much of the way there it went, from 0 to 1: it glides there
// over motionHover from the row it was on, easing out as it follows a key.
// A key that repeats as it glides, a row far off, or less motion, puts it
// there at once.
func (a *app) glideTo(lines []sessionLine, i int, now time.Time, reduce bool) (y, there float32) {
	return a.sessions.glide.to(len(lines), i, func(j int) string { return lines[j].key() }, func(j int) (float32, bool) {
		return a.lineH(lines[j]) + sessionRowGap, true
	}, now, reduce)
}

// to is glideTo for any list of n rows: key gives row j's key, and step
// how far row j's top is from the next one's, false for a row the choice
// does not glide over, which puts it there at once.
func (g *choiceGlide) to(n, i int, key func(int) string, step func(int) (float32, bool), now time.Time, reduce bool) (y, there float32) {
	if k := key(i); g.key != k {
		y = 0
		if g.key != "" && !reduce && g.row >= 0 && g.row < n && key(g.row) == g.key &&
			abs(g.row-i) <= choiceGlideSpan && now.Sub(g.at) >= motionHover {
			lo, hi := min(g.row, i), max(g.row, i)
			for j := lo; j < hi; j++ {
				d, ok := step(j)
				if !ok {
					y = 0
					break
				}
				y += d
			}
			if g.row < i {
				y = -y
			}
		}
		g.key, g.y, g.at = k, y, now
	}
	g.row = i
	k := float32(now.Sub(g.at)) / float32(motionHover)
	if g.y == 0 || k >= 1 {
		g.y = 0
		return 0, 1
	}
	there = ui.EaseOut(k)
	return g.y * (1 - there), there
}

type choiceLook struct {
	shown      bool
	fill, ring style.Color
}

// choiceMark paints the current row's highlight at its position on the way
// from the previous row. Only the moving highlight requests another paint.
func choiceMark(row ui.Element, look func() choiceLook, motion func(time.Time) (float32, float32, float32)) {
	state := ui.NewMemo(look)
	ui.Watch(state.Get, func(_, _ choiceLook) { row.Repaint() })
	row.Draw(func(p *ui.Painter, r ui.Rect) {
		s := state.Peek()
		if !s.shown {
			return
		}
		y, there, fade := motion(p.Now())
		r.Y += y
		p.Fill(r, s.fill.Alpha(1-fade), 6)
		p.Border(r, s.ring.Alpha(there*there), 1, 6)
		if y != 0 || fade != 0 {
			p.AnimationFrame()
		}
	})
}

// noteChoice notes the key of the session chosen in lines.
func (st *sessionsState) noteChoice(lines []sessionLine) {
	st.rowKey = ""
	if st.row >= 0 && st.row < len(lines) {
		st.rowKey = lines[st.row].key()
	}
}

// sessionsView is the Sessions view: the query, which folders, and the
// sessions.
// sessionsView retains its query and its virtual list while readings arrive.
func (a *app) sessionsView() {
	c := ui.Current()
	p, st := a.pal, &a.sessions
	a.readSessions()
	items := ui.NewSignalFunc([]sessionLine(nil), func(a, b []sessionLine) bool {
		return len(a) == len(b) && (len(a) == 0 || &a[0] == &b[0])
	})
	var cancel func()
	ui.OnCleanup(func() {
		if cancel != nil {
			cancel()
		}
	})
	query := st.query
	ui.Watch(a.uiChanges, func(_, _ uint64) {
		now := c.Now()
		if st.query != query {
			query = st.query
			st.row, st.rowKey, st.reveal = 0, "", ""
		}
		rows := a.keepChoice(a.sessionLines(a.sessionRows(), now), now)
		a.sessionLooks()
		st.keepSelection(rows)
		items.Set(rows)
		if !st.goneEnd.IsZero() {
			if cancel != nil {
				cancel()
			}
			cancel = c.After(max(st.goneEnd.Sub(now), 0), a.changed)
		}
	})
	ui.Show(func() bool { a.uiChanges(); return !st.loaded }, func() {
		ui.ProgressBar(-1).Key("sessions-activity").Style(style.Height(2), style.Radius(0)).Label(locales.SessionsReading())
	}, func() { ui.Box().Key("sessions-activity").Style(style.Height(2)) })
	ui.Column().Style(style.Padding(0, 12, 6, 12), style.Gap(6)).Children(func() {
		in := a.searchField("sessions-query", &st.query, locales.SessionsFind(), &st.input, nil)
		if st.focusQuery {
			st.focusQuery = false
			in.Element.AutoFocus()
		}
		in.OnSubmit(func() {
			rows := items.Peek()
			if i := sessionAt(rows, st.row); i >= 0 && i < len(rows) {
				a.resumeSession(rows[i].s)
				a.changed()
			}
		})
		in.Element.OnKey(func(k ui.KeyEvent) bool {
			if k.Mods == endsMods() && (k.Key == ui.KeyHome || k.Key == ui.KeyEnd) {
				st.endKey = k.Key
			} else if k.Mods != 0 || k.Key != ui.KeyUp && k.Key != ui.KeyDown && k.Key != ui.KeyPageUp && k.Key != ui.KeyPageDown {
				return false
			}
			a.sessionKeys(items.Peek(), func(m ui.Modifiers, key ui.Key) bool { return m == k.Mods && key == k.Key }, true)
			a.changed()
			return true
		})
		ui.Show(func() bool { a.uiChanges(); return a.root != "" }, func() {
			scope := ui.NewSignal(st.all)
			ui.Watch(scope.Get, func(value, _ int) {
				if value != st.all {
					st.all = value
					a.changed()
				}
			})
			ui.Watch(func() int { a.uiChanges(); return st.all }, func(value, _ int) { scope.Set(value) })
			ui.Segmented(scope, locales.SessionsThisProject(), locales.SessionsAllProjects()).Key("sessions-scope")
		})
	})
	ui.Show(func() bool { a.uiChanges(); return !st.loaded }, a.sessionsSkeleton, func() {
		type emptyState struct{ empty, all, archived, searched bool }
		ui.DynamicOn(func() emptyState {
			a.uiChanges()
			return emptyState{len(items.Get()) == 0, st.all == 1 || a.root == "", st.archived, st.query != ""}
		}, func(k emptyState) {
			if k.empty {
				a.sessionsEmpty()
			}
		})
		if st.skeleton {
			st.skeleton, st.shownAt = false, c.Now()
		}
		choice := ui.NewSignal("")
		list := ui.List(items, sessionLine.key, func(r sessionLine, lr ui.ListRow) {
			now := c.Now()
			if r.head {
				a.sessionsHead(r, now)
			} else {
				a.sessionRow(r, lr, now)
			}
		}).Select(choice).Header(func(r sessionLine) bool { return r.head }).RowLabel(func(r sessionLine) string {
			if r.head {
				return r.day.name()
			}
			return r.s.Label()
		}).OnActivate(func(r sessionLine) {
			if r.session() {
				a.resumeSession(r.s)
				a.changed()
			}
		}).Style(style.Grow(1), style.Padding(0, 6, 8, 6), style.Gap(sessionRowGap))
		list.SelectionColor(style.Transparent).SelectionTextColor(p.text)
		st.list = list
		out := list.Element.Key("sessions").FocusRing(false)
		if c.Now().Sub(st.shownAt) < motionShow {
			out.Style(style.Enter(style.Opacity(0)), ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: motionShow, Ease: ui.EaseOut}}))
		}
		size := out.Size()
		ui.Watch(func() float32 { return size.Get().Height }, func(h, _ float32) { st.listH = h })
		ui.Watch(a.uiChanges, func(_, _ uint64) {
			rows := items.Peek()
			st.noteChoice(rows)
			choice.Set(st.rowKey)
		})
		ui.Watch(choice.Get, func(key, _ string) {
			rows := items.Peek()
			i := slices.IndexFunc(rows, func(r sessionLine) bool { return r.key() == key })
			if pre := st.row; i != pre {
				st.row = i
				a.skipGone(rows, pre)
				st.noteChoice(rows)
				st.keepSelection(rows)
				st.showChoice(rows, cmp.Compare(st.row, pre))
				a.changed()
			}
		})
		out.OnKey(func(k ui.KeyEvent) bool { return a.sessionListKey(items.Peek(), k) }).
			ObserveInput(func(ev ui.InputEvent) {
				if ev.Kind != ui.InputCommand {
					return
				}
				rows := items.Peek()
				switch ev.Text {
				case "selectAll":
					a.selectAllSessions(rows)
					a.changed()
				case "copy":
					a.copySessionSelection(rows)
				}
			})
		ui.OnCleanup(func() {
			if st.list == list {
				st.list = nil
			}
		})
	})
}

func (a *app) copySessionSelection(rows []sessionLine) bool {
	st := &a.sessions
	if st.row < 0 || st.row >= len(rows) || !rows[st.row].session() {
		return false
	}
	paths := transcriptsOf(st.pickedSessions(rows, rows[st.row]))
	if len(paths) == 0 {
		return false
	}
	a.copyTranscripts(paths)
	return true
}

func (a *app) sessionListKey(rows []sessionLine, k ui.KeyEvent) bool {
	st := &a.sessions
	if len(rows) == 0 {
		return false
	}
	switch {
	case k.Mods == ui.Shift:
		var to int
		d := 1
		switch k.Key {
		case ui.KeyUp:
			to, d = sessionStep(rows, st.row, -1), -1
		case ui.KeyDown:
			to = sessionStep(rows, st.row, 1)
		case ui.KeyHome:
			to, d = sessionAt(rows, 0), -1
		case ui.KeyEnd:
			to = sessionStep(rows, len(rows), -1)
		default:
			return false
		}
		a.selectSessionRow(rows, to, ui.Shift)
		st.showChoice(rows, d)
	case k.Mods == ui.Cmd && k.Key == ui.KeyA:
		a.selectAllSessions(rows)
	case k.Mods == ui.Cmd && k.Key == ui.KeyC:
		return a.copySessionSelection(rows)
	case k.Mods == 0 && (k.Key == ui.KeyPageUp || k.Key == ui.KeyPageDown):
		a.sessionKeys(rows, func(m ui.Modifiers, key ui.Key) bool { return m == 0 && key == k.Key }, false)
	case k.Mods == 0 && (k.Key == ui.KeyBackspace || k.Key == ui.KeyDelete):
		if st.row >= 0 && st.row < len(rows) && rows[st.row].session() {
			a.archiveSessions(st.pickedSessions(rows, rows[st.row]), st.archived)
		}
	case k.Mods == 0 && k.Key == ui.KeyEscape:
		if st.selectedRows().Len() > 0 {
			st.selectedRows().Clear()
		} else {
			st.input.Focus()
		}
	default:
		return false
	}
	a.changed()
	return true
}

// sessionsHeadH is the height of the head of a day, and sessionRowH of a
// session's row.
const (
	sessionsHeadH = 26
	sessionRowH   = 40
	// sessionWhyH is how much taller a row is that says why the query
	// found it.
	sessionWhyH = 15
	// sessionIconSize is the size of the icon of a row's agent, as tall as
	// the line it leads.
	sessionIconSize = 12
	// sessionRowGap is the room between rows, so that the chosen row and
	// the one under the pointer read as two.
	sessionRowGap = 2
)

// sessionsHead heads the sessions of a day, with how many there are. It
// stays at the top as they scroll under it, and comes and goes with the
// day's rows, as a reading brings the first or drops the last.
func (a *app) sessionsHead(r sessionLine, now time.Time) {
	p := a.pal
	head := ui.Row().Style(style.Grow(1), style.Height(sessionsHeadH), style.Padding(4, 6, 0, 6), style.Align(style.Center), style.Gap(6), style.Background(p.chrome))
	a.openShut(head, r, sessionsHeadH, now)
	head.Children(func() {
		size, spacing := p.titleLook(10.5, 0.4)
		ui.Text(p.title(r.day.name())).Style(style.FontSize(size), style.FontWeight(600), style.LetterSpacing(spacing), style.TextColor(p.muted), style.SingleLine(true), style.Shrink(1))
		ui.Spacer()
		ui.Text(strconv.Itoa(r.count)).Style(style.FontSize(10.5), style.FontFeatures("tnum"), style.TextColor(p.faint), style.SingleLine(true), style.NoShrink(true)).
			ContentTransition(ui.ContentTransition{Numeric: true})
	})
}

// sessionsSkeleton is what the view shows while it reads the sessions
// the first time: the shapes of rows, where the rows will be, so that
// nothing moves as they come.
func (a *app) sessionsSkeleton() {
	p := a.pal
	a.sessions.skeleton = true
	bar := p.text.Alpha(0.07)
	ui.Column().Key("sessions-skeleton").Style(style.Padding(0, 6, 8, 6), style.Gap(sessionRowGap), style.Grow(1)).Children(func() {
		ui.Row().Style(style.Height(sessionsHeadH), style.Padding(4, 6, 0, 6), style.Align(style.Center)).Children(func() {
			ui.Box().Style(style.Width(44), style.Height(7)).Style(style.Radius(3.5), style.Background(bar))
		})
		for i, w := range []float32{0.78, 0.6, 0.86, 0.52, 0.7} {
			ui.Row().Key(i).Style(style.Height(sessionRowH), style.Padding(0, 6, 0, 6), style.Align(style.Center)).Children(func() {
				ui.Column().Style(style.Grow(1), style.Gap(7)).Children(func() {
					ui.Box().Style(style.Width(style.Percent(w*100)), style.Height(8), style.Radius(4), style.Background(bar))
					ui.Row().Children(func() {
						ui.Box().Style(style.Width(70), style.Height(6)).Style(style.Radius(3), style.Background(bar))
						ui.Spacer()
						ui.Box().Style(style.Width(36), style.Height(6)).Style(style.Radius(3), style.Background(bar))
					})
				})
			})
		}
	})
}

// sessionsEmpty is what the view shows with no session to show: that
// none matches the query, or that there are none, and which agents' it
// lists.
func (a *app) sessionsEmpty() {
	p := a.pal
	st := &a.sessions
	if st.query != "" {
		ui.Text(locales.SessionsNoMatch()).Style(style.FontSize(12), style.TextColor(p.muted), style.Padding(10, 18, 0, 18))
		return
	}
	msg, hint, icon := locales.SessionsNone(), locales.SessionsHint(), iconClock()
	switch {
	case st.archived:
		msg, hint, icon = locales.SessionsNoneArchived(), locales.SessionsArchivedHint(), iconArchive()
	case st.all == 1 || a.root == "":
		msg = locales.SessionsNoneAll()
	}
	ui.Column().Key("sessions-empty").Style(style.Padding(28, 20, 8, 20), style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		popUp(ui.Box().Key("badge").Style(style.Width(44), style.Height(44)).Style(style.Radius(22), style.Background(p.text.Alpha(0.06)), style.Justify(style.Center), style.Align(style.Center))).Children(func() {
			ui.Icon(icon).Style(style.FontSize(20), style.TextColor(p.muted))
		})
		ui.Text(msg).Style(style.FontSize(13), style.FontWeight(600), style.TextColor(p.text), style.TextAlign(style.Center), style.Margin(4, 0, 0, 0))
		ui.Text(hint).Style(style.FontSize(12), style.TextColor(p.muted), style.TextAlign(style.Center), style.LineHeight(1.45))
	})
}

// sessionRow is the row of a session: its title, and under it what it
// does while it runs in herdr-core, its agent, by its icon and name, and its
// folder, and at the
// end when it was used last, where the pointer over it shows buttons that
// resume it and copy how to, as its menu does; keyed, as the row chosen
// while the list has the keyboard, it shows them too. The words of the
// query are marked in the title, in the accent, and in the agent and
// folder, in the color of text. A dot before it says what it does while
// it runs. The chosen row has the background of the
// choice; the one under the pointer fades its own in with its buttons. A
// row that came with a reading of the sessions fades in as it opens its
// place, and the rows under it slide down; one a reading dropped fades out
// as it closes its place, and they slide up. It drags the file of its
// transcript while there is one.
func (a *app) sessionRow(l sessionLine, lr ui.ListRow, now time.Time) {
	c := ui.Current()
	p := a.pal
	st := &a.sessions
	s := l.s
	look := func() *sessionLook { a.uiChanges(); return a.sessionLook(l) }
	lk := look().live
	h := a.lineH(l)
	going := !l.gone.IsZero()
	hover := ui.NewSignal(false)
	chosen := func() bool { return lr.Selected() || st.selectedRows().Has(l.key()) }
	keyed := func() bool { return lr.Selected() && st.list != nil && st.list.FocusWithin() }
	hot := func() bool { return !going && (hover.Get() || keyed()) }
	reveal := ui.AnimateTo(func() float32 { return unit(hot()) }, ui.Animation{Duration: motionHover})
	row := ui.Row().Style(style.Grow(1), style.Gap(8), style.Align(style.Center), style.Height(h), style.Padding(0, 6, 0, 6), style.Radius(6), hoverFade,
		style.Background(func() style.Color {
			if lr.Selected() {
				return style.Transparent
			}
			if chosen() {
				return p.active
			}
			return p.hover.Alpha(reveal.Get())
		})).
		Tooltip(func() string { return look().tip }).OnHover(hover.Set)
	choiceMark(row, func() choiceLook {
		a.uiChanges()
		if !lr.Selected() {
			return choiceLook{}
		}
		s := choiceLook{shown: true}
		if st.selection.Len() == 0 || st.selection.Has(l.key()) {
			s.fill = p.active.Alpha(0.5 + 0.5*unit(keyed() || st.input.Focused()))
		}
		if keyed() {
			s.ring = p.accent.Alpha(0.45)
		}
		return s
	}, func(now time.Time) (float32, float32, float32) {
		i := lr.Index()
		if i < 0 || i >= len(st.shown) {
			return 0, 1, 0
		}
		y, there := a.glideTo(st.shown, i, now, c.Preferences().ReduceMotion)
		return y, there, 0
	})
	a.openShut(row, l, h, now)
	row.ContextMenu(func(m *ui.Menu) {
		if going {
			return
		}
		m.Item(locales.SessionsResume()).Shortcut(0, ui.KeyEnter).OnClick(func() { a.resumeSession(s) })
		m.Separator()
		m.Item(locales.SessionsCopyCommand()).OnClick(func() {
			cmd := a.agentEnv().ResumeCommand(s)
			a.copyText(cmd)
		})
		// Of several sessions chosen, the menu of one copies their IDs.
		ids := st.pickedSessions(st.shown, l)
		label := locales.SessionsCopyID()
		if len(ids) > 1 {
			label = locales.SessionsCopyIDs(len(ids))
		}
		m.Item(label).OnClick(func() { a.copySessionIDs(ids) })
		// What was said in it, of an agent that keeps it in a file, and of
		// several chosen, in theirs, as a drag of the row offers them.
		m.Separator()
		none := !isFile(s.Transcript)
		paths := transcriptsOf(ids)
		m.Item(locales.SessionsCopyTranscript()).Shortcut(ui.Cmd, ui.KeyC).Disabled(len(paths) == 0).OnClick(func() { a.copyTranscripts(paths) })
		m.Item(locales.SessionsOpenTranscript()).Disabled(none).OnClick(func() { a.openFile(s.Transcript, true) })
		m.Item(revealLabel()).Disabled(none).OnClick(func() { a.host.reveal(s.Transcript) })
		// Archive, or Restore of those archived, of the sessions chosen
		// with it too.
		m.Separator()
		label = locales.SessionsArchive()
		switch {
		case st.archived && len(ids) > 1:
			label = locales.SessionsRestoreN(len(ids))
		case st.archived:
			label = locales.SessionsRestore()
		case len(ids) > 1:
			label = locales.SessionsArchiveN(len(ids))
		}
		m.Item(label).Shortcut(0, ui.KeyBackspace).OnClick(func() {
			restore := st.archived
			a.archiveSessions(ids, restore)
			a.changed()
		})
	})
	if !going && isFile(s.Transcript) {
		f := &fileDrag{path: s.Transcript}
		f.more = func() []string {
			var paths []string
			for _, o := range st.pickedSessions(st.shown, l) {
				if o.Transcript != s.Transcript && isFile(o.Transcript) {
					paths = append(paths, o.Transcript)
				}
			}
			return paths
		}
		a.dragFile(row, f)
	}
	if !going {
		sidebarRowClick(row, func(clicks int, mods ui.Modifiers) {
			a.selectSessionRow(st.shown, lr.Index(), mods)
			switch {
			case clicks >= 2:
				a.resumeSession(s)
			case mods == 0:
				if o, open := st.open[lk]; open {
					if !a.showOpen(o, s.Key()) {
						a.resumeSession(s)
					}
				} else if st.list != nil {
					st.list.Focus()
				}
			case st.list != nil:
				st.list.Focus()
			}
			a.changed()
		})
	}
	type status struct {
		running bool
		rec     termstatus.StatusRecord
		since   time.Time
	}
	current := func() status {
		a.uiChanges()
		if live, ok := st.running[lk]; ok {
			return status{true, a.liveRecord(live), st.liveSince[lk]}
		}
		return status{}
	}
	row.Children(func() {
		dot := ui.Box().Key("dot").Style(style.Width(7), style.Height(7), style.NoShrink(true))
		dot.Children(func() {
			ui.DynamicOn(current, func(state status) {
				if !state.running {
					return
				}
				rec := state.rec
				on := ui.Box().Key("on").Style(style.Width(7), style.Height(7), dotPop).Tooltip(progLine(rec))
				col := a.progColor(rec.State)
				var pulse time.Time
				breathe := false
				if !c.Preferences().ReduceMotion {
					switch rec.State {
					case termstatus.StatusWorking:
						breathe = true
					case termstatus.StatusBlocked:
						if c.Now().Sub(state.since) < pulseFor {
							pulse = state.since
						}
					}
				}
				on.Draw(func(pt *ui.Painter, r ui.Rect) { liveDot(pt, r, col, pulse, breathe) })
			})
		})
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(3)).Children(func() {
			ui.Spans(func() []ui.Span { return look().title }).Style(style.FontSize(12.5), style.SingleLine(true), style.Overflow(style.ClipX))
			ui.Row().Style(style.Gap(5), style.Align(style.Center), style.MinWidth(0)).Children(func() {
				// The agent's icon leads, and stays put as the rest moves.
				ui.Box().Key("agent").Style(style.Width(sessionIconSize), style.Height(sessionIconSize)).Style(style.NoShrink(true)).Children(func() {
					ui.DynamicOn(func() *ui.SVG { return look().icon }, func(icon *ui.SVG) {
						ui.Icon(icon).Style(style.FontSize(sessionIconSize), style.TextColor(func() style.Color { return look().tint }))
					})
				})
				// What a session does opens its room as it starts to run,
				// and the agent and folder move over for it.
				ui.Show(func() bool { return current().running }, func() {
					ui.Text(func() string { _, what := progParts(current().rec); return what }).Key("state").
						Style(style.FontSize(11), style.TextColor(func() style.Color { return a.progColor(current().rec.State) }),
							style.SingleLine(true), style.NoShrink(true), wordIn)
				})
				ui.Spans(func() []ui.Span { return look().meta }).Key("meta").Style(style.FontSize(11), style.SingleLine(true), style.Overflow(style.ClipX), style.Shrink(1)).Style(slideAlong)
				ui.Spacer()
				ui.DynamicOn(func() openTerm { a.uiChanges(); return st.open[lk] }, func(o openTerm) {
					if o.owner != nil && !going {
						a.sessionOpenChip(o)
					}
				})
				ui.Text(func() string { return look().agoAt(s.Updated, c.Now()) }).Style(style.FontSize(11), style.FontFeatures("tnum"), style.TextColor(p.faint), style.SingleLine(true), style.NoShrink(true), style.Padding(0, 0, 0, 6), style.Opacity(func() float32 { return 1 - reveal.Get() }))
			})
			ui.Show(func() bool { return len(look().why) > 0 }, func() {
				ui.Spans(func() []ui.Span { return look().why }).Key("why").Style(style.FontSize(11), style.SingleLine(true), style.Overflow(style.ClipX))
			})
		})
		ui.Show(hot, func() {
			bg := p.hover.Over(p.chrome)
			if chosen() {
				bg = p.active.Over(p.chrome)
			}
			ui.Row().Key("actions").Style(style.Position(style.Absolute), style.Right(0), style.Top(0), style.Bottom(0), ui.LiveOpacity(reveal)).Children(func() {
				ui.Box().Style(style.Width(16), ui.GradientFill(ui.LinearGradient{From: bg.Alpha(0), To: bg, Angle: 90}))
				ui.Row().Style(style.Gap(2), style.Padding(0, 6, 0, 2), style.Align(style.Center), style.Background(bg), style.Radius(0, 6, 6, 0)).Children(func() {
					a.sessionActions(s)
				})
			})
		})
	})
}

// lookKey is what the looks of the rows depend on: the rows shown, and
// the colors, which change as the theme fades to another.
type lookKey struct {
	rows                       sessionsKey
	text, accent, faint, muted style.Color
	locale                     string
}

// sessionLook is what a session's row shows of it, in spans with the
// words of the query marked, and its tip: made once for the rows shown,
// their colors and language, rather than each frame the row is built, as
// while a hover fades or the rows a reading brought come in. live is the
// session's key in what runs in herdr-core.
type sessionLook struct {
	title, meta, why []ui.Span
	tip, live        string
	// icon is the icon of its agent, in tint.
	icon *ui.SVG
	tint style.Color
	// ago is how long ago the session was used, which holds from agoFrom
	// until agoUntil, the minute it counts.
	ago               string
	agoFrom, agoUntil time.Time
}

// agoAt is how long ago a session used at updated was, as of now: said
// again only once the minute it counts from updated is over, rather than
// each frame.
func (lk *sessionLook) agoAt(updated, now time.Time) string {
	if lk.agoUntil.IsZero() || now.Before(lk.agoFrom) || !now.Before(lk.agoUntil) {
		d := now.Sub(updated)
		m := d / time.Minute
		if d < 0 && d%time.Minute != 0 {
			m--
		}
		lk.ago = ago(updated, now)
		lk.agoFrom = updated.Add(m * time.Minute)
		lk.agoUntil = lk.agoFrom.Add(time.Minute)
	}
	return lk.ago
}

// sessionLooks readies the looks for the rows of this frame: those made
// for other rows or colors go, and the query is split into its words
// again.
func (a *app) sessionLooks() {
	st, p := &a.sessions, a.pal
	k := lookKey{st.rowsKey, p.text, p.accent, p.faint, p.muted, i18n.Locale()}
	if st.looks != nil && k == st.looksKey {
		return
	}
	// A row a reading dropped keeps its look as it goes, though its agent
	// may have gone with it.
	st.goneLooks = nil
	if was := st.looksKey; st.looks != nil && was.rows.query == k.rows.query && k.rows.version != was.rows.version {
		was.rows.version = k.rows.version
		if was == k {
			st.goneLooks = st.looks
		}
	}
	st.looks, st.looksKey = map[string]*sessionLook{}, k
	st.words = strings.Fields(strings.ToLower(st.query))
}

// sessionLook is the look of the row of l, made the first time it shows.
func (a *app) sessionLook(l sessionLine) *sessionLook {
	st, p, s := &a.sessions, a.pal, l.s
	if lk, ok := st.looks[l.key()]; ok {
		return lk
	}
	if lk, ok := st.goneLooks[l.key()]; ok && !l.gone.IsZero() {
		st.looks[l.key()] = lk
		return lk
	}
	words := st.words
	lk := &sessionLook{
		title: wordSpans(s.Label(), words, p.text, p.accent),
		meta:  wordSpans(a.sessionMeta(s), words, p.faint, p.text),
		tip:   s.Dir + "\n" + s.ID + "\n" + dateTime(s.Updated.Local()),
		live:  liveKey(s.Harness, s.ID),
	}
	lk.icon, lk.tint = agentIcon(p, s.Harness)
	if why := a.sessionWhy(s, words); why != "" {
		lk.why = wordSpans(why, words, p.muted, p.text)
	}
	if st.looks != nil {
		st.looks[l.key()] = lk
	}
	return lk
}

// liveDot paints the dot of a session that runs, of col, in r. While
// breathe, a ring swells from it and fades every two pulseBeats, slower
// and fainter than a call, at 20 frames a second; for pulseFor from
// pulse, unless it is zero, it calls as a terminal's badge does as its
// program begins to wait. The window paints them without building the
// view.
func liveDot(pt *ui.Painter, r ui.Rect, col style.Color, pulse time.Time, breathe bool) {
	if !beacon(pt, r, col, pulse, 0.9, 0.45) && breathe {
		beat := 2 * pulseBeat
		ring(pt, r, col, float32(pt.Now().UnixNano()%int64(beat))/float32(beat), 0.7, 0.3)
		pt.AnimationFrameRate(20)
	}
	pt.Fill(r, col, r.W/2)
}

// sessionWhy is what of a session the query finds that its row does not
// show, for the row to say why it is there: around the first word of
// words in neither its title nor what goes under it, its first prompt,
// its folder, from ~, or its id, the first that has it. It is "" when the
// row shows every word.
func (a *app) sessionWhy(s agents.Session, words []string) string {
	if len(words) == 0 {
		return ""
	}
	shown := strings.ToLower(s.Label() + "\n" + a.sessionMeta(s))
	var hidden []string
	if s.Title != "" && s.Prompt != "" {
		hidden = append(hidden, s.Prompt)
	}
	if s.Dir != "" {
		hidden = append(hidden, shortenHome(s.Dir))
	}
	if s.Label() != s.ID {
		hidden = append(hidden, s.ID)
	}
	for _, w := range words {
		if strings.Contains(shown, w) {
			continue
		}
		for _, h := range hidden {
			if i := strings.Index(strings.ToLower(h), w); i >= 0 {
				return snippetAt(h, i, len(w))
			}
		}
	}
	return ""
}

// snippetLead is how many bytes of text before a match its snippet keeps.
const snippetLead = 24

// snippetAt is text cut to show the run at i of n bytes of its lower
// case near its start: from a word that starts at most snippetLead before
// it, after an ellipsis. Text whose lower case is not as long as it is
// stays whole, as i would not be its own.
func snippetAt(text string, i, n int) string {
	if i <= snippetLead || len(strings.ToLower(text)) != len(text) || i+n > len(text) {
		return text
	}
	from := i - snippetLead
	if sp := strings.IndexByte(text[from:i], ' '); sp >= 0 {
		from += sp + 1
	} else {
		from = i
	}
	for from < i && !utf8.RuneStart(text[from]) {
		from++
	}
	return "…" + text[from:]
}

// sessionOpenChip says that the terminal o shows a session: "In tab" for
// one of this project, or the name of the project of another window, with
// a tip that says a click shows it. It tints as the pointer comes.
func (a *app) sessionOpenChip(o openTerm) {
	p := a.pal
	label, tip := locales.SessionsInTab(), locales.SessionsTerminalOpen()
	if dir := o.owner.folder(); o.owner != a && dir != "" {
		name := filepath.Base(dir)
		label, tip = name, locales.SessionsTerminalOpenIn(name)
	}
	chip := ui.Row().Key("open").Style(style.Gap(3), style.Align(style.Center), style.Padding(1, 5, 1, 4), style.Radius(4), style.NoShrink(true)).
		Tooltip(tip).Style(wordIn)
	chip.Style(style.Background(p.text.Alpha(0.06)), style.Hover(style.Background(p.hover)), hoverFade).Children(func() {
		ui.Icon(iconTerminal()).Style(style.FontSize(11), style.TextColor(p.muted))
		ui.Text(label).Style(style.FontSize(11), style.TextColor(p.muted), style.SingleLine(true))
	})
}

// sessionActions are the buttons of a session's row: one resumes it,
// one copies the command that does, and one archives it, or restores it
// of those archived.
func (a *app) sessionActions(s agents.Session) {
	a.smallButton(iconTerminal(), locales.SessionsResume()).OnClick(func() { a.resumeSession(s) })
	a.smallButton(iconCopy(), locales.SessionsCopyCommand()).OnClick(func() {
		cmd := a.agentEnv().ResumeCommand(s)
		a.copyText(cmd)
	})
	icon, label, restore := iconArchive(), locales.SessionsArchive(), a.sessions.archived
	if restore {
		icon, label = iconUnarchive(), locales.SessionsRestore()
	}
	a.smallButton(icon, label).OnClick(func() { a.archiveSessions([]agents.Session{s}, restore) })
}

// sessionRef is what tells the session s apart as it is archived: its
// agent, its Claude Code folder and its id, as its Key does.
func sessionRef(s agents.Session) settings.SessionRef {
	return settings.SessionRef{Agent: string(s.Harness), Root: s.Root, ID: s.ID}
}

// sessionRefOfKey is the ref of the session of a Key.
func sessionRefOfKey(k string) settings.SessionRef {
	agent, rest, _ := strings.Cut(k, "\x00")
	root, id, _ := strings.Cut(rest, "\x00")
	return settings.SessionRef{Agent: agent, Root: root, ID: id}
}

// archiveSessions archives ss, which the list then leaves out and the
// view's Archived shows, or, with restore, brings them back to the list;
// a toast says so, and undoes it. Only Lidelle's state changes: the agents'
// files, and a terminal one runs in, are let be.
func (a *app) archiveSessions(ss []agents.Session, restore bool) {
	refs := make([]settings.SessionRef, len(ss))
	for i, s := range ss {
		refs[i] = sessionRef(s)
	}
	if restore {
		gone := a.settings.Unarchive(refs)
		if len(gone) == 0 {
			return
		}
		a.archivedChanged()
		a.tell(note{message: locales.SessionsRestored(len(gone)), label: locales.ButtonUndo(), action: func() {
			a.settings.Archive(gone)
			a.archivedChanged()
		}})
		return
	}
	now := time.Now()
	add := make([]settings.ArchivedSession, len(refs))
	for i, r := range refs {
		add[i] = settings.ArchivedSession{SessionRef: r, At: now}
	}
	added := a.settings.Archive(add)
	if len(added) == 0 {
		return
	}
	a.archivedChanged()
	a.tell(note{message: locales.SessionsArchived(len(added)), label: locales.ButtonUndo(), action: func() {
		back := make([]settings.SessionRef, len(added))
		for i, as := range added {
			back[i] = as.SessionRef
		}
		a.settings.Unarchive(back)
		a.archivedChanged()
	}})
}

// archivedChanged has every project's Sessions view list the sessions
// again, as which are archived changed.
func (a *app) archivedChanged() {
	for _, p := range a.projects() {
		p.invalidate()
	}
}

// toggleArchivedSessions shows the sessions archived in the Sessions
// view, or, as it shows them, the others, with the keyboard in its query.
func (a *app) toggleArchivedSessions() {
	if !a.hasSessions() {
		return
	}
	st := &a.sessions
	st.archived = !st.archived || a.window.SidebarView != "sessions" || a.window.SidebarClosed
	st.row, st.rowKey, st.reveal = 0, "", ""
	st.selectedRows().Clear()
	st.anchor, st.cursor = "", ""
	a.showSessions()
}

// sessionsTitleActions are the buttons of the Sessions view's title: one
// shows the sessions archived, or the others again, marked while it does.
func (a *app) sessionsTitleActions() {
	st := &a.sessions
	b := a.iconButton(iconArchive(), a.withKey(locales.CmdViewArchivedSessions(), "view.archivedSessions"), st.archived)
	if st.archived {
		// On while it shows them, as a switch of the sidebar is.
		b.Style(style.Background(a.pal.active))
	}
	b.OnClick(func() {
		a.post(a.toggleArchivedSessions)
	})
}

// wordSpans is text in spans of normal, with each run of it that one of
// words, in lower case, finds, ignoring case, in hit and a heavier weight.
// With no words, it is the one span of text.
func wordSpans(text string, words []string, normal, hit style.Color) []ui.Span {
	if len(words) == 0 {
		return []ui.Span{{Text: text, Style: style.TextColor(normal)}}
	}
	// low is text in lower case, and at where each of its bytes came
	// from in text, as a rune's lower case can be longer or shorter.
	var b strings.Builder
	at := make([]int, 0, len(text)+1)
	for i, r := range text {
		n := b.Len()
		b.WriteRune(unicode.ToLower(r))
		for range b.Len() - n {
			at = append(at, i)
		}
	}
	at = append(at, len(text))
	low := b.String()
	on := make([]bool, len(text))
	for _, w := range words {
		for from := 0; from < len(low); {
			k := strings.Index(low[from:], w)
			if k < 0 || w == "" {
				break
			}
			lo, hi := at[from+k], at[from+k+len(w)]
			for j := lo; j < hi; j++ {
				on[j] = true
			}
			from += k + len(w)
		}
	}
	var spans []ui.Span
	start := 0
	for i := 1; i <= len(text); i++ {
		if i < len(text) && on[i] == on[start] {
			continue
		}
		sp := ui.Span{Text: text[start:i], Style: style.TextColor(normal)}
		if on[start] {
			sp.Style = style.Of(style.TextColor(hit), style.FontWeight(650))
		}
		spans = append(spans, sp)
		start = i
	}
	return spans
}

// sessionMeta is what a session's row says under its title, after its
// agent's icon, what tells sessions apart first, as the narrow panel cuts
// its end: its agent, the config folder of Claude Code other than
// ~/.claude, by the name after .claude-, and its folder when the view
// lists every folder's.
func (a *app) sessionMeta(s agents.Session) string {
	parts := []string{s.Harness.Name()}
	if base := filepath.Base(s.Root); s.Root != "" && base != ".claude" {
		parts = append(parts, cmp.Or(strings.TrimPrefix(base, ".claude-"), base))
	}
	if (a.sessions.all == 1 || a.root == "") && s.Dir != "" {
		parts = append(parts, filepath.Base(s.Dir))
	}
	return strings.Join(parts, " · ")
}

// liveRecord is what a session running in herdr-core does, as its
// terminal here says it, or else as hc does.
func (a *app) liveRecord(live hcAgent) termstatus.StatusRecord {
	if live.term != nil {
		if r, ok := live.term.status.Top(); ok {
			return r
		}
	}
	for _, p := range a.projects() {
		for _, t := range p.terms {
			if t.hc == live.addr && live.addr != "" {
				if r, ok := t.status.Top(); ok {
					return r
				}
			}
		}
	}
	return termstatus.StatusRecord{State: live.state, App: live.harness.App(), Progress: -1}
}

// copyText puts text on the clipboard, and says so.
func (a *app) copyText(text string) {
	a.services.WriteClipboard(text)
	a.tell(note{message: locales.CopiedText(text)})
}

// copySessionIDs puts the IDs of sessions on the clipboard, a line each,
// and says so.
func (a *app) copySessionIDs(ss []agents.Session) {
	if len(ss) == 1 {
		a.copyText(ss[0].ID)
		return
	}
	ids := make([]string, len(ss))
	for i, s := range ss {
		ids[i] = s.ID
	}
	a.services.WriteClipboard(strings.Join(ids, "\n"))
	a.tell(note{message: locales.SessionsCopiedIDs(len(ids))})
}

// transcriptsOf are the files of the transcripts of sessions, of those
// that have one.
func transcriptsOf(ss []agents.Session) []string {
	var paths []string
	for _, s := range ss {
		if isFile(s.Transcript) {
			paths = append(paths, s.Transcript)
		}
	}
	return paths
}

// copyTranscripts puts the files of sessions' transcripts on the
// clipboard, as a drag of them offers them, and says so.
func (a *app) copyTranscripts(paths []string) {
	if err := a.host.copyFiles(paths); err != nil {
		a.fail("%s", locales.FailCopy(err.Error()))
		return
	}
	if len(paths) == 1 {
		a.tell(note{message: locales.SessionsCopiedTranscript()})
		return
	}
	a.tell(note{message: locales.SessionsCopiedTranscripts(len(paths))})
}

// resumeSession resumes a session in a tab of an editor column, with the
// keyboard in it: the terminal of herdr-core it runs in shows, or one here
// that resumed it before, in the column it is in, or else a terminal of its
// folder starts in the column that has the keyboard, which runs the
// agent's command that resumes it.
//
// One archived comes back to the list as it resumes.
func (a *app) resumeSession(s agents.Session) {
	resumed := true
	defer func() {
		if resumed && a.settings.Unarchive([]settings.SessionRef{sessionRef(s)}) != nil {
			a.archivedChanged()
		}
	}()
	k := liveKey(s.Harness, s.ID)
	if o, ok := a.sessions.open[k]; ok && a.showOpen(o, s.Key()) {
		return
	}
	if live, ok := a.sessions.running[k]; ok {
		if live.addr != "" {
			a.showHCTerminal(live.addr, live.cwd, s.Harness)
			return
		}
	}
	key := s.Key()
	for _, p := range a.projects() {
		for _, t := range p.terms {
			if t.resumed == key && a.showOpen(openTerm{p, t}, key) {
				return
			}
		}
	}
	if fi, err := os.Stat(s.Dir); s.Dir == "" || err != nil || !fi.IsDir() {
		a.tell(note{message: locales.SessionsDirGone(s.Dir)})
		resumed = false
		return
	}
	t := a.startTerminal(s.Dir)
	if t == nil {
		resumed = false
		return
	}
	cmd := a.agentEnv().ResumeCommand(s)
	t.agent, t.resumed = s.Harness, key
	t.sessionTitle, t.program = s.Label(), programOf(cmd)
	a.terminalInColumn(t, true)
	// The shell runs it once it starts, as typed ahead.
	t.term.Send([]byte(cmd + "\r"))
}

// programOf is the program a shell command runs: its first word but the
// variables it sets, as CLAUDE_CONFIG_DIR=… claude.
func programOf(cmd string) string {
	for _, w := range strings.Fields(cmd) {
		if !strings.Contains(w, "=") {
			return w
		}
	}
	return ""
}

// terminalInColumn shows a terminal in a tab, with the keyboard in it: in
// the tab it has, or, one just started or of the panel, in a new tab after
// the one shown in the column that has the keyboard, which grows in.
func (a *app) terminalInColumn(t *session, fresh bool) {
	col := a.column()
	switch {
	case t.tab != nil:
		a.showTerminal(t)
	case fresh:
		a.terminalTab(col, col.active+1, t, true)
	default:
		a.terminalToColumn(t, col, col.active+1)
	}
}

// showHCTerminal shows the terminal of herdr-core at addr, which runs an
// agent's session, in a tab of a column: one here that shows it, or a new
// one attached to it, in dir.
func (a *app) showHCTerminal(addr, dir string, agent agents.Harness) {
	for _, s := range a.terms {
		if s.hc == addr {
			s.agent = agent
			a.terminalInColumn(s, false)
			return
		}
	}
	if s := a.attachTerminal(addr, dir); s != nil {
		s.agent = agent
		a.terminalInColumn(s, true)
	}
}

// hasSessions is whether the project lists sessions: those read are of
// this machine, which a remote folder's are not. It knows so before the
// project starts and opens its folder.
func (a *app) hasSessions() bool {
	dir := a.folder()
	return dir != "" && !remote.Is(dir)
}

// showSessions shows the sessions in the sidebar, with the keyboard in
// their query.
func (a *app) showSessions() {
	if !a.hasSessions() {
		return
	}
	a.window.SidebarClosed, a.window.SidebarView = false, "sessions"
	a.settings.Changed()
	if a.sessions.input.Valid() {
		a.sessions.input.Focus()
	} else {
		a.sessions.focusQuery = true
	}
	a.changed()
}
