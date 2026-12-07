package main

import (
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"lidelle/internal/bg"
	"lidelle/internal/git"
	"lidelle/locales"
)

// How many lines of a failed job's log go to the terminal, and how often
// the box reads the checks again while one runs.
const (
	checkLogLines = 3000
	checksEvery   = 30 * time.Second
)

// checksPicker is the box of the checks of the branch's pull request, or
// of a commit: ↵ sends the log of a failed job to the terminal, ⌘↵ runs it
// again.
type checksPicker struct {
	repoRoot string
	open     bool
	// number is the pull request's, hash the commit's when it is not one.
	number int
	hash   string
	query  string
	sel    int
	// checks are those gh listed, and err why it could not; poll asks gh
	// again while one of them runs.
	checks []git.Check
	poll   bg.Poller[checksAsked]
	err    string
}

// checksAsked is what gh was asked the checks of: a pull request, or a
// commit, of a work tree.
type checksAsked struct {
	repoRoot string
	number   int
	hash     string
}

func (p *checksPicker) asked() checksAsked { return checksAsked{p.repoRoot, p.number, p.hash} }

// name is what the box is of: #12, or a commit's short hash.
func (p *checksPicker) name() string {
	if p.hash != "" {
		return git.ShortHash(p.hash)
	}
	return "#" + strconv.Itoa(p.number)
}

// openChecks shows the checks of the branch's pull request, on the page
// of its tab, else the box of those of the commit at HEAD, once pushed.
func (a *gitContext) openChecks() {
	if !a.live() {
		return
	}
	if pr := a.currentPR(); pr != nil {
		a.openChecksOf(pr.Number)
		return
	}
	if st := a.git.status; st != nil && st.Head != "" && !a.git.unpushed[st.Head] {
		a.openCommitChecks(st.Head)
		return
	}
	a.app.fail("%s", locales.PrNoneForBranch())
}

// openCommitChecks shows the box of the checks of commit hash.
func (a *gitContext) openCommitChecks(hash string) {
	if !a.live() {
		return
	}
	if !a.app.online() {
		a.app.fail("%s", locales.NotConnectedTo(a.app.conn.Host))
		return
	}
	a.app.checks = checksPicker{open: true, repoRoot: a.git.repo.Root, hash: hash}
	a.readChecks()
}

// readChecks asks gh for the checks of the box's pull request, and asks
// again a while later when one still runs.
func (a *gitContext) readChecks() {
	pick := &a.app.checks
	// Asked for, they are read whatever their age.
	key := pick.asked()
	if !pick.poll.Start(key, 0) {
		return
	}
	r, g, number, hash := a.git.repo, a.git, pick.number, pick.hash
	bg.Go(func() {
		defer recoverCrash()
		var checks []git.Check
		var err error
		if hash != "" {
			checks, err = r.CommitCheckList(hash)
		} else {
			checks, err = r.PRChecks(number)
		}
		a.app.post(func() {
			if !pick.poll.Done(key) {
				return
			}
			switch {
			case err == nil:
				pick.checks, pick.err, g.ghOK = checks, "", true
			case errors.Is(err, git.ErrNoGH):
				g.ghOK = false
				pick.err = locales.PrNoGitHub()
			default:
				pick.err = err.Error()
			}
			pick.poll.Keep(key, checksEvery, a.app.invalidate)
		})
	})
}

// checksRunning is whether a check of the box still runs.
func (p *checksPicker) checksRunning() bool {
	for _, c := range p.checks {
		if c.Bucket == "pending" {
			return true
		}
	}
	return false
}

// checkChoices are the checks whose workflow, name or description has the
// words of the query.
func (a *app) checkChoices() []git.Check {
	words := strings.Fields(strings.ToLower(a.checks.query))
	var out []git.Check
	for _, ch := range a.checks.checks {
		text := strings.ToLower(ch.Title() + " " + ch.Description)
		ok := true
		for _, w := range words {
			ok = ok && strings.Contains(text, w)
		}
		if ok {
			out = append(out, ch)
		}
	}
	return out
}

// checkFailed is whether the job of a check failed or was cancelled, for
// its log to be read and the job run again.
func checkFailed(ch git.Check) bool {
	return ch.IsJob() && (ch.Bucket == "fail" || ch.Bucket == "cancel")
}

// sendCheckLog reads the end of the log of a failed job and pastes it into
// the terminal used last, as a message to the agent in it, without
// pressing Enter; with no terminal, or with copyOnly, it copies it. where
// is what the check is of, as "pull request #12".
func (a *gitContext) sendCheckLog(ch git.Check, where string, copyOnly bool) {
	r := a.git.repo
	a.app.tell(note{message: locales.ChecksReadingLog(ch.Title())})
	bg.Go(func() {
		defer recoverCrash()
		log, err := r.JobLog(ch, checkLogLines)
		a.app.post(func() {
			if err != nil {
				a.app.fail("%s", locales.ChecksLogFailed(ch.Title(), err.Error()))
				return
			}
			text := formatCheckLog(ch, where, log)
			switch {
			case copyOnly:
				a.app.services.WriteClipboard(text)
				a.app.tell(note{message: locales.ChecksLogCopied(ch.Title())})
			case a.app.pasteToTerminal(text):
				a.app.tell(note{message: locales.ChecksLogSent(ch.Title())})
			default:
				a.app.services.WriteClipboard(text)
				a.app.tell(note{message: locales.ChecksNoTerminal(ch.Title())})
			}
		})
	})
}

// formatCheckLog is the log of a failed job as a message to an agent: what
// failed, and where, then the lines of the log.
func formatCheckLog(ch git.Check, where string, log string) string {
	lines := strings.Split(log, "\n")
	var b strings.Builder
	fmt.Fprintf(&b, "The CI check %q failed on %s", ch.Title(), where)
	if ch.Link != "" {
		b.WriteString(": " + ch.Link)
	}
	fmt.Fprintf(&b, "\nThe last %d lines of its log:\n", len(lines))
	f := fence(lines)
	b.WriteString(f + "\n" + log + "\n" + f + "\n")
	return b.String()
}

// rerunCheck runs the job of a check of commit hash, "" for the pull
// request's, again, then reads the checks, the pull request and the
// commit's again to show it running.
func (a *gitContext) rerunCheck(ch git.Check, hash string) {
	r, g := a.git.repo, a.git
	bg.Go(func() {
		defer recoverCrash()
		err := r.RerunJob(ch)
		a.app.post(func() {
			if err != nil {
				a.app.fail("%s", locales.ChecksRerunFailed(ch.Title(), err.Error()))
				return
			}
			a.app.tell(note{message: locales.ChecksRerunning(ch.Title())})
			if g.repo == r {
				g.prPoll.Expire()
				if hash == "" && g.status != nil {
					hash = g.status.Head
				}
				a.recheckCommit(hash)
			}
			if pick := &a.app.checks; pick.open && pick.repoRoot == r.Root {
				a.readChecks()
			}
		})
	})
}

// checkIcon is the icon and the color of how a check went.
func checkIcon(p *palette, ch git.Check) (*ui.SVG, s.Color) {
	switch ch.Bucket {
	case "pass":
		return iconCheck(), p.addedFg
	case "fail":
		return iconX(), p.dangerFg
	case "pending":
		return iconClock(), p.modifiedFg
	case "cancel":
		return iconStopSquare(), p.muted
	}
	return iconMinus(), p.faint
}

// prChecksView is the box of the checks of the pull request.
func (a *app) prChecksView() {
	ui.Show(func() bool { a.uiChanges(); return a.checks.open }, a.prChecksOverlay)
}

func (a *app) prChecksOverlay() {
	pick := &a.checks
	if !pick.open {
		return
	}
	g := a.repositoryForRoot(pick.repoRoot)
	if g.git.repo == nil || g.git.repo.Root != pick.repoRoot {
		pick.open = false
		return
	}
	if pick.checksRunning() && pick.poll.Due(pick.asked(), checksEvery) {
		g.readChecks()
	}
	items := pickerItems(a, &pick.query, &pick.sel, a.checkChoices)
	p := a.pal
	hash, name := pick.hash, pick.name()
	where := "pull request " + name
	title := locales.ChecksTitle(name)
	none := locales.ChecksNone()
	if hash != "" {
		where = "commit " + hash
		title, none = locales.ChecksOfCommit(name), locales.ChecksNoneOfCommit()
	}
	run := func(do func()) {
		pick.open = false
		a.post(do)
	}
	send := func(ch git.Check) { run(func() { g.sendCheckLog(ch, where, false) }) }
	copyLog := func(ch git.Check) { run(func() { g.sendCheckLog(ch, where, true) }) }
	rerun := func(ch git.Check) { run(func() { g.rerunCheck(ch, hash) }) }
	openLink := func(ch git.Check) { run(func() { a.services.OpenURL(ch.Link) }) }
	ui.Overlay(func() {
		back := a.dialogBack()
		back.Children(func() {
			box := a.floating(ui.Column().Style(s.Width(600), s.MaxWidth(s.Percent(92)), s.Margin(titleBarH+8, 0, 0, 0), s.Radius(10)), true).Style(s.Overflow(s.Clip)).Role(ui.RoleDialog).Label(title)
			box.Children(func() {
				ui.Row().Style(s.Padding(10, 14), s.BorderColor(p.border), s.BorderWidth(0, 0, 1, 0)).Children(func() {
					a.pickerInput("checks-input", &pick.query, locales.ChecksFind(name), title, &pick.sel,
						func() int { return len(items.Get()) }, func(k ui.KeyEvent) bool {
							ch, ok := pickItemAt(items.Peek(), pick.sel)
							if !ok || k.Key != ui.KeyEnter {
								return false
							}
							switch {
							case k.Mods == ui.Cmd && checkFailed(ch):
								rerun(ch)
							case k.Mods == 0 && checkFailed(ch):
								send(ch)
							case k.Mods == 0 && ch.Link != "":
								openLink(ch)
							default:
								return false
							}
							return true
						})
				})
				ui.ScrollView().Key("checks-results").Style(s.MaxHeight(380), s.Padding(6)).Children(func() {
					ui.Dynamic(func() {
						choices := items.Get()
						switch {
						case pick.poll.Running() && len(pick.checks) == 0:
							ui.Text(locales.ChecksLoading()).Style(s.FontSize(13), s.TextColor(p.muted), s.Padding(7, 10))
						case pick.err != "" && len(pick.checks) == 0:
							ui.Text(pick.err).Style(s.FontSize(13), s.TextColor(p.muted), s.Padding(7, 10))
						case len(pick.checks) == 0:
							ui.Text(none).Style(s.FontSize(13), s.TextColor(p.muted), s.Padding(7, 10))
						case len(choices) == 0:
							ui.Text(locales.ChecksNoMatch()).Style(s.FontSize(13), s.TextColor(p.muted), s.Padding(7, 10))
						}
						for i, ch := range choices {
							// As tall with actions as without.
							row := ui.ButtonBase().Key("check:"+strconv.Itoa(i)+":"+ch.Link+":"+ch.Name).Style(s.Width(s.Fill), s.MinHeight(30), s.Padding(5, 10), s.Gap(10), s.Radius(6), s.Align(s.Center)).Label(ch.Title())
							hover := a.pickerRow(row, func() bool { return i == pick.sel })
							row.Children(func() {
								icon, col := checkIcon(p, ch)
								ui.Icon(icon).Style(s.FontSize(14), s.TextColor(col))
								ui.Text(ch.Title()).Style(s.FontSize(13), s.TextColor(p.text), s.SingleLine(true), s.Shrink(1), s.MinWidth(0))
								ui.Text(ch.Description).Style(s.FontSize(12), s.TextColor(p.faint), s.SingleLine(true), s.Shrink(1), s.Grow(1), s.MinWidth(0))
								ui.Show(func() bool { a.uiChanges(); return i == pick.sel || hover.Get() }, func() {
									if checkFailed(ch) {
										a.smallButton(iconSend(), locales.ChecksSend()).OnClick(func() {
											send(ch)
										})
										a.smallButton(iconCopy(), locales.ChecksCopyLog()).OnClick(func() {
											copyLog(ch)
										})
										a.smallButton(iconRefresh(), locales.ChecksRerun()).OnClick(func() {
											rerun(ch)
										})
									}
									if ch.Link != "" {
										a.smallButton(iconExternal(), locales.PrOpenOnGitHub()).OnClick(func() {
											openLink(ch)
										})
									}
								})
							})
							row.ContextMenu(func(m *ui.Menu) {
								failed := checkFailed(ch)
								m.Item(locales.ChecksSend()).Disabled(!failed).OnClick(func() {
									send(ch)
								})
								m.Item(locales.ChecksCopyLog()).Disabled(!failed).OnClick(func() {
									copyLog(ch)
								})
								m.Item(locales.ChecksRerun()).Disabled(!failed).OnClick(func() {
									rerun(ch)
								})
								m.Separator()
								m.Item(locales.PrOpenOnGitHub()).Disabled(ch.Link == "").OnClick(func() {
									openLink(ch)
								})
							})
							row.OnClick(func() { pick.sel = i; a.changed() })
						}
					})
				})
				a.checksFooter()
			})
			close := func() { pick.open = false; a.changed() }
			box.OnPressOutside(close)
			back.OverlayShortcut(0, ui.KeyEscape, close)
		})
	})
}

// checksFooter shows the keys of the box of the checks.
func (a *app) checksFooter() {
	p := a.pal
	ui.Row().Style(s.Height(30), s.Padding(0, 14), s.Gap(14), s.Align(s.Center), s.Background(p.hover), s.BorderColor(p.border), s.BorderWidth(1, 0, 0, 0)).Children(func() {
		hint := func(keys, label string) {
			ui.Row().Style(s.Gap(6), s.Align(s.Center)).Children(func() {
				a.keycaps(keys)
				ui.Text(label).Style(s.FontSize(11.5), s.TextColor(p.muted), s.SingleLine(true))
			})
		}
		hint("⏎", locales.ChecksSend())
		hint(keyText("CmdOrCtrl+Enter"), locales.ChecksRerun())
		ui.Spacer()
		hint("esc", locales.QuickClose())
	})
}
