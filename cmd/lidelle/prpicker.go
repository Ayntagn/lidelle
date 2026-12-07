package main

import (
	"errors"
	"strconv"
	"strings"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"lidelle/internal/bg"
	"lidelle/internal/git"
	"lidelle/locales"
)

// prPicker is the box of the pull requests open, whose changes ↵ shows; a
// number typed opens that one, whatever its state.
type prPicker struct {
	repoRoot string
	open     bool
	query    string
	sel      int
	// prs are those open as gh listed them, loading set while it runs,
	// and err why it failed.
	prs     []git.PRListed
	loading bool
	err     string
}

// prChoice is a row of the box: a pull request listed, or the one of the
// number typed.
type prChoice struct {
	number  int
	title   string
	detail  string
	current bool
	typed   bool // the number typed, which the title names
}

// openPRPicker shows the box of the pull requests, reading those open.
func (a *gitContext) openPRPicker() {
	if !a.live() {
		return
	}
	if !a.app.online() {
		a.app.fail("%s", locales.NotConnectedTo(a.app.conn.Host))
		return
	}
	pick := &a.app.prs
	*pick = prPicker{open: true, repoRoot: a.git.repo.Root, loading: true}
	if o := a.githubOverview(); o != nil {
		// Those the GitHub view read: no need to ask again.
		pick.prs, pick.loading = o.PRList(), false
		return
	}
	r, g := a.git.repo, a.git
	bg.Go(func() {
		defer recoverCrash()
		prs, err := r.PullRequests()
		a.app.post(func() {
			if pick.repoRoot != r.Root {
				return
			}
			pick.loading = false
			switch {
			case err == nil:
				pick.prs, g.ghOK = prs, true
			case errors.Is(err, git.ErrNoGH):
				g.ghOK = false
				pick.err = locales.PrNoGitHub()
			default:
				pick.err = err.Error()
			}
		})
	})
}

// prChoices are the rows of the box: the pull request of the number
// typed, then the branch's, then those open whose number, title, author
// or branch has the words of the query.
func (a *gitContext) prChoices() []prChoice {
	pick := &a.app.prs
	query := strings.TrimSpace(pick.query)
	var out []prChoice
	seen := map[int]bool{}
	if n, err := strconv.Atoi(strings.TrimPrefix(query, "#")); err == nil && n > 0 {
		out = append(out, prChoice{number: n, title: locales.PrPickerNumber("#" + strconv.Itoa(n)), typed: true})
		seen[n] = true
	}
	words := strings.Fields(strings.ToLower(query))
	match := func(s string) bool {
		s = strings.ToLower(s)
		for _, w := range words {
			if !strings.Contains(s, strings.TrimPrefix(w, "#")) {
				return false
			}
		}
		return true
	}
	if pr := a.currentPR(); pr != nil && !seen[pr.Number] {
		title := ""
		for _, l := range pick.prs {
			if l.Number == pr.Number {
				title = l.Title
			}
		}
		if match("#" + strconv.Itoa(pr.Number) + " " + title + " " + a.branch()) {
			out = append(out, prChoice{number: pr.Number, title: title, detail: a.branch(), current: true})
			seen[pr.Number] = true
		}
	}
	for _, l := range pick.prs {
		if seen[l.Number] || !match("#"+strconv.Itoa(l.Number)+" "+l.Title+" "+l.Author+" "+l.HeadRef) {
			continue
		}
		detail := l.HeadRef
		if l.Author != "" {
			detail = l.Author + " · " + detail
		}
		if l.Draft {
			detail = locales.PrDraft() + " · " + detail
		}
		out = append(out, prChoice{number: l.Number, title: l.Title, detail: detail})
	}
	return out
}

// prPickerView is the box of the pull requests: ↵ opens the changes of the
// one chosen in a tab.
func (a *app) prPickerView() {
	ui.Show(func() bool { a.uiChanges(); return a.prs.open }, a.prPickerOverlay)
}

func (a *app) prPickerOverlay() {
	pick := &a.prs
	if !pick.open {
		return
	}
	g := a.repositoryForRoot(pick.repoRoot)
	if g.git.repo == nil || g.git.repo.Root != pick.repoRoot {
		pick.open = false
		return
	}
	items := pickerItems(a, &pick.query, &pick.sel, g.prChoices)
	p := a.pal
	open := func(n int) {
		pick.open = false
		a.post(func() { g.openPullRequest(n, prConversation) })
	}
	ui.Overlay(func() {
		back := a.dialogBack()
		back.Children(func() {
			box := a.floating(ui.Column().Style(style.Width(600), style.MaxWidth(style.Percent(92)), style.Margin(titleBarH+8, 0, 0, 0), style.Radius(10)), true).Style(style.Overflow(style.Clip)).Role(ui.RoleDialog).Label(locales.CmdGitOpenPullRequest())
			box.Children(func() {
				ui.Row().Style(style.Padding(10, 14), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(func() {
					a.pickerInput("pr-input", &pick.query, locales.PrPickerFind(), locales.CmdGitOpenPullRequest(), &pick.sel,
						func() int { return len(items.Get()) }, func(k ui.KeyEvent) bool {
							if ch, ok := pickItemAt(items.Peek(), pick.sel); k.Key == ui.KeyEnter && k.Mods == 0 && ok {
								open(ch.number)
								return true
							}
							return false
						})
				})
				ui.ScrollView().Key("pr-results").Style(style.MaxHeight(380), style.Padding(6)).Children(func() {
					ui.Dynamic(func() {
						choices := items.Get()
						switch {
						case pick.loading && len(choices) == 0:
							ui.Text(locales.PrPickerLoading()).Style(style.FontSize(13), style.TextColor(p.muted), style.Padding(7, 10))
						case pick.err != "" && len(choices) == 0:
							ui.Text(pick.err).Style(style.FontSize(13), style.TextColor(p.muted), style.Padding(7, 10))
						case len(choices) == 0:
							ui.Text(locales.PrPickerNone()).Style(style.FontSize(13), style.TextColor(p.muted), style.Padding(7, 10))
						}
						for i, ch := range choices {
							number := "#" + strconv.Itoa(ch.number)
							row := ui.ButtonBase().Key("pr:"+number).Style(style.Width(style.Fill), style.Padding(5, 10), style.Gap(10), style.Radius(6), style.Align(style.Center)).Label(number + " " + ch.title)
							a.pickerRow(row, func() bool { return i == pick.sel })
							row.Children(func() {
								ui.Icon(iconPullRequest()).Style(style.FontSize(14), style.TextColor(p.muted))
								if !ch.typed {
									ui.Text(number).Style(style.FontSize(13), style.TextColor(p.muted), style.SingleLine(true), style.NoShrink(true))
								}
								ui.Text(ch.title).Style(style.FontSize(13), style.TextColor(p.text), style.SingleLine(true), style.Shrink(1), style.MinWidth(0))
								ui.Text(ch.detail).Style(style.FontSize(12), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1), style.Grow(1), style.MinWidth(0))
								if ch.current {
									ui.Text(locales.PrPickerCurrent()).Style(style.FontSize(11), style.TextColor(p.accent), style.SingleLine(true), style.NoShrink(true))
								}
							})
							row.OnClick(func() {
								open(ch.number)
							})
						}
					})
				})
			})
			close := func() { pick.open = false; a.changed() }
			box.OnPressOutside(close)
			back.OverlayShortcut(0, ui.KeyEscape, close)
		})
	})
}
