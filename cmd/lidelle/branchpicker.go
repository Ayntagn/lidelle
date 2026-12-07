package main

import (
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/git"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// branchPicker is the box that switches branches: the branches, local and
// of the remotes, found by name, the one committed to last first, and
// the name typed, to create a branch of.
type branchPicker struct {
	repoRoot string
	open     bool
	query    string
	sel      int
	loading  bool
	// branches are those read when the box opened, names their names, and
	// results those the query matches.
	branches []git.Branch
	names    branchNames
	results  []workspace.Match
	shown    string // the query the results are of
	stale    bool
}

// branchNames are the names of branches, local and of remotes.
type branchNames []string

// hasBranch reports whether name is a branch's, or a remote's branch's without
// the remote, as "feature" of "origin/feature", which switching to by
// name checks out.
func (b *branchPicker) hasBranch(name string) bool {
	for _, br := range b.branches {
		if br.Name == name {
			return true
		}
		if _, short, ok := strings.Cut(br.Name, "/"); br.Remote && ok && short == name {
			return true
		}
	}
	return false
}

// openBranchPicker shows the box of the branches, reading them in the
// background.
func (a *gitContext) openBranchPicker() {
	if !a.live() || !a.git.canMutate() {
		return
	}
	r := a.git.repo
	if r == nil {
		return
	}
	b := &a.app.branches
	*b = branchPicker{open: true, loading: true, repoRoot: r.Root}
	bg.Go(func() {
		bs, err := r.BranchList()
		a.app.post(func() {
			if !b.open || b.repoRoot != r.Root || a.git.repo != r {
				return
			}
			b.loading = false
			if err != nil {
				a.gitFailed(err)
				return
			}
			// A remote's branch that a local one tracks by its name shows
			// as the local one.
			local := map[string]bool{}
			for _, br := range bs {
				if !br.Remote {
					local[br.Name] = true
				}
			}
			b.branches = slices.DeleteFunc(bs, func(br git.Branch) bool {
				_, name, _ := strings.Cut(br.Name, "/")
				return br.Remote && local[name]
			})
			// The branch checked out comes first, then the local branches, then
			// those of the remotes, each the one committed to last first.
			cur := a.branch()
			rank := func(br git.Branch) int {
				switch {
				case br.Remote:
					return 2
				case br.Name == cur:
					return 0
				}
				return 1
			}
			slices.SortStableFunc(b.branches, func(x, y git.Branch) int { return rank(x) - rank(y) })
			b.names = make(branchNames, len(b.branches))
			for i, br := range b.branches {
				b.names[i] = br.Name
			}
			b.stale = true
		})
	})
}

func (a *gitContext) closeBranchPicker() {
	a.app.branches.open = false
	if a.app.focus != paneTerminal {
		a.app.focusColumn()
	}
}

// branchChoice is a row of the box: a branch, or the name typed, to
// create.
type branchChoice struct {
	prompt bool   // ask for the name of a new branch
	create string // the name of the branch to create, "" for a branch
	at     int    // the result shown, for a branch
}

// branchChoices returns the rows of the box: the branches the query
// matches, preceded by creating a branch when the query is empty or
// names no existing branch, local or of a remote.
func (a *gitContext) branchChoices() []branchChoice {
	b := &a.app.branches
	var out []branchChoice
	if name := strings.TrimSpace(b.query); !b.loading {
		if name == "" {
			out = append(out, branchChoice{prompt: true})
		} else if validBranch(name) && !b.hasBranch(name) {
			out = append(out, branchChoice{create: name})
		}
	}
	for i := range b.results {
		out = append(out, branchChoice{at: i})
	}
	return out
}

// validBranch reports whether a name may be a branch's, as far as the
// box checks before Git does.
func validBranch(name string) bool {
	if name == "" || name == "HEAD" || strings.HasPrefix(name, "-") || strings.HasSuffix(name, ".") ||
		strings.ContainsAny(name, " ~^:?*[\\") || strings.Contains(name, "..") || strings.Contains(name, "@{") {
		return false
	}
	for _, r := range name {
		if r < 32 || r == 127 {
			return false
		}
	}
	for _, part := range strings.Split(name, "/") {
		if part == "" || strings.HasPrefix(part, ".") || strings.HasSuffix(part, ".lock") {
			return false
		}
	}
	return true
}

// chooseBranch does what a row of the box does: switches to its branch,
// or creates the branch typed from the one checked out.
func (a *gitContext) chooseBranch(ch branchChoice) {
	b := &a.app.branches
	if !a.live() || !a.git.canMutate() || !b.open || b.repoRoot != a.git.repo.Root {
		return
	}
	if ch.prompt {
		a.closeBranchPicker()
		a.askNewBranch()
		return
	}
	if ch.create != "" {
		a.closeBranchPicker()
		a.switchBranch(ch.create, true)
		return
	}
	if ch.at < 0 || ch.at >= len(b.results) {
		return
	}
	br := b.branches[b.results[ch.at].Index]
	a.closeBranchPicker()
	name := br.Name
	if br.Remote {
		// Git makes the local branch that tracks it, of the same name.
		_, name, _ = strings.Cut(br.Name, "/")
	}
	if name != a.branch() {
		a.switchBranch(name, false)
	}
}

// branchPickerView shows the box of the branches while it is open.
func (a *gitContext) branchPickerView() {
	b := &a.app.branches
	if !b.open {
		return
	}
	p := a.app.pal
	type results struct {
		choices []branchChoice
		query   string
		loading bool
	}
	options := ui.NewMemoFunc(func() results {
		a.app.uiChanges()
		changed := b.stale || b.shown != b.query
		if changed {
			b.results = workspace.Fuzzy(b.names, strings.TrimSpace(b.query), 200)
			if strings.TrimSpace(b.query) == "" {
				// Every branch, the one committed to last first.
				b.results = b.results[:0]
				for i := range b.names {
					b.results = append(b.results, workspace.Match{Index: i})
				}
			}
			b.shown, b.stale, b.sel = b.query, false, 0
		}
		choices := a.branchChoices()
		if changed && len(b.results) > 0 && len(choices) > len(b.results) {
			// Enter keeps switching to the first match; creating is explicit
			// until the query matches no branch.
			b.sel = 1
		}
		return results{choices, b.query, b.loading}
	}, func(a, b results) bool {
		return a.query == b.query && a.loading == b.loading && slices.Equal(a.choices, b.choices)
	})

	ui.Overlay(func() {
		back := a.app.dialogBack()
		back.Children(func() {
			box := a.app.floating(ui.Column().Style(style.Width(560), style.MaxWidth(style.Percent(92)), style.Margin(titleBarH+8, 0, 0, 0), style.Radius(10)), true).Style(style.Overflow(style.Clip)).
				Role(ui.RoleDialog).Label(locales.BranchSwitchLabel())
			box.Children(func() {
				ui.Row().Style(style.Padding(10, 14), style.Gap(10), style.Align(style.Center), style.BorderColor(p.border), style.BorderWidth(0, 0, 1, 0)).Children(func() {
					ui.Icon(iconBranch()).Style(style.FontSize(15), style.TextColor(p.muted))
					a.app.pickerInput("branch-input", &b.query, locales.BranchPlaceholder(), locales.BranchSwitchLabel(), &b.sel,
						func() int { return len(options.Get().choices) }, func(k ui.KeyEvent) bool {
							choices := options.Peek().choices
							if k.Mods != 0 || k.Key != ui.KeyEnter || b.sel < 0 || b.sel >= len(choices) {
								return false
							}
							ch := choices[b.sel]
							a.app.post(func() { a.chooseBranch(ch) })
							return true
						}).Disabled(func() bool { a.app.uiChanges(); return !a.git.canMutate() })
				})
				ui.Dynamic(func() {
					choices := options.Get().choices

					switch {
					case len(choices) > 0:
						ui.ScrollView().Key("branch-results").Style(style.MaxHeight(380), style.Padding(6)).Children(func() {
							for i, ch := range choices {
								// Without a query the branches are in two groups, each under
								// a heading that no key reaches.
								if group := b.groupOf(ch); group != "" && (i == 0 || b.groupOf(choices[i-1]) != group) {
									ui.Text(group).Style(style.FontSize(11.5), style.TextColor(p.faint), style.Padding(6, 10, 2, 10))
								}
								a.branchRow(ch, i)
								if i == 0 && (ch.prompt || ch.create != "") && len(choices) > 1 {
									ui.Box().Style(style.Height(1), style.Background(p.border), style.Margin(4, 6))
								}
							}
						})
					case b.loading:
						ui.Text(locales.BranchReading()).Style(style.FontSize(13), style.TextColor(p.muted), style.Padding(12, 16))
					default:
						ui.Text(locales.BranchNoMatches()).Style(style.FontSize(13), style.TextColor(p.muted), style.Padding(12, 16))
					}
				})

				ui.DynamicOn(func() bool {
					a.app.uiChanges()
					choices := options.Get().choices
					return b.sel >= 0 && b.sel < len(choices) && (choices[b.sel].prompt || choices[b.sel].create != "")
				}, func(create bool) {
					action := locales.QuickSwitchAction()
					if create {
						action = locales.QuickCreateAction()
					}
					a.app.quickFooter(false, action, locales.BranchTypeToCreate(), false, false)
				})

			})
			close := func() { a.closeBranchPicker(); a.app.changed() }
			box.OnPressOutside(close)
			back.OverlayShortcut(0, ui.KeyEscape, close)
		})
	})
}

// groupOf is the heading of the group a row of the box is in when the
// query is empty: the local branches, then those of the remotes; "" for
// the rows that are not branches, and for every row with a query.
func (b *branchPicker) groupOf(ch branchChoice) string {
	if ch.prompt || ch.create != "" || strings.TrimSpace(b.query) != "" {
		return ""
	}
	if b.branches[b.results[ch.at].Index].Remote {
		return locales.BranchRemoteGroup()
	}
	return locales.BranchLocalGroup()
}

// matchSpans is name in spans, the runs of it at positions, which the
// query matched, in the accent color. The runs are slices of name, so a
// row costs no copy of its text.
func matchSpans(name string, positions []int, p *palette) []ui.Span {
	var spans []ui.Span
	k, start, on := 0, 0, false
	for at := range name {
		for k < len(positions) && positions[k] < at {
			k++
		}
		if hit := k < len(positions) && positions[k] == at; hit != on {
			if at > start {
				spans = append(spans, matchSpan(name[start:at], on, p))
			}
			start, on = at, hit
		}
	}
	if len(name) > start {
		spans = append(spans, matchSpan(name[start:], on, p))
	}
	return spans
}

// matchSpan is text of a match, or of the rest, in its color.
func matchSpan(text string, match bool, p *palette) ui.Span {
	sp := ui.Span{Text: text, Style: style.TextColor(p.text)}
	if match {
		sp.Style = style.Of(style.TextColor(p.accent), style.FontWeight(650))
	}
	return sp
}

// branchRow is a row of the box of the branches: a branch, with the
// characters the query matched in the accent color, a check by the one
// checked out, and beneath it who made its last commit, how long ago, and
// its subject; or the branch to create.
func (a *gitContext) branchRow(ch branchChoice, i int) {
	b := &a.app.branches
	p := a.app.pal
	var br git.Branch
	var positions []int
	var key, label string
	switch {
	case ch.prompt:
		key, label = "create", locales.CreateBranchEllipsis()
	case ch.create != "":
		key, label = "create", locales.BranchCreateLabel(ch.create)
	default:
		m := b.results[ch.at]
		br, positions = b.branches[m.Index], m.Positions
		key, label = "branch:"+br.Name, br.Name
	}
	row := ui.ButtonBase().Key(key).Style(style.Padding(5, 10), style.Gap(10), style.Radius(6), style.Justify(style.Start), style.Align(style.Center)).Label(label).Disabled(!a.git.canMutate())
	a.app.pickerRow(row, func() bool { return i == b.sel })
	row.OnClick(func() {
		a.app.post(func() { a.chooseBranch(ch) })
	})
	row.Style(hoverFade)
	row.Children(func() {
		if ch.prompt || ch.create != "" {
			ui.Icon(iconPlus()).Style(style.FontSize(14), style.TextColor(p.accent))
			if ch.prompt {
				ui.Text(label).Style(style.FontSize(13), style.TextColor(p.text), style.SingleLine(true), style.Shrink(1))
			} else {
				ui.RichText(func() { ui.Text(locales.BranchCreatePrefix()); ui.Text(ch.create).Style(style.FontWeight(650)) }).Style(style.FontSize(13), style.TextColor(p.text), style.SingleLine(true), style.Shrink(1))
			}
			ui.Spacer()
			if from := a.branch(); from != "" {
				ui.Text(locales.BranchFrom(from)).Style(style.FontSize(12), style.TextColor(p.faint), style.SingleLine(true), style.NoShrink(true))
			}
			return
		}
		icon, col := iconBranch(), p.muted
		if br.Remote {
			icon = iconFetch()
		}
		current := !br.Remote && br.Name == a.branch()
		if current {
			icon, col = iconCheck(), p.accent
		}
		ui.Icon(icon).Style(style.FontSize(14), style.TextColor(col))
		ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(2)).Children(func() {
			ui.Spans(matchSpans(br.Name, positions, p)).Style(style.FontSize(13), style.SingleLine(true))
			info := []string{br.Author, br.Subject}
			if !br.Time.IsZero() {
				info = []string{br.Author, shortAgo(br.Time, time.Now()), br.Subject}
			}
			info = slices.DeleteFunc(info, func(s string) bool { return s == "" })
			ui.Text(strings.Join(info, " • ")).Style(style.FontSize(12), style.TextColor(p.faint), style.SingleLine(true))
		})
	})
}

// pickerItems retains a picker's result data until the query or available
// choices change, keeping keyboard movement within the existing rows.
func pickerItems[T comparable](a *app, query *string, selected *int, find func() []T) *ui.Memo[[]T] {
	previous := *query
	return ui.NewMemoFunc(func() []T {
		a.uiChanges()
		if *query != previous {
			*selected, previous = 0, *query
		}
		items := find()
		*selected = min(max(*selected, 0), max(len(items)-1, 0))
		return items
	}, slices.Equal)
}

func pickItemAt[T any](items []T, i int) (T, bool) {
	if i >= 0 && i < len(items) {
		return items[i], true
	}
	var zero T
	return zero, false
}

func (a *app) pickerInput(key string, query *string, placeholder, label string, selected *int, count func() int, activate func(ui.KeyEvent) bool) ui.Element {
	in := ui.TextInputBase(a.bindSidebarText(query)).Placeholder(placeholder)
	in.OnSubmit(func() { activate(ui.KeyEvent{Key: ui.KeyEnter}) })
	el := in.Element.Key(key).Style(style.Grow(1), style.FontSize(14)).Label(label).AutoFocus()
	el.OnKey(func(k ui.KeyEvent) bool {
		if k.Mods != 0 || k.Key != ui.KeyUp && k.Key != ui.KeyDown {
			return k.Mods != 0 && activate(k)
		}
		delta := -1
		if k.Key == ui.KeyDown {
			delta = 1
		}
		*selected = max(0, min(*selected+delta, count()-1))
		a.changed()
		return true
	})
	return a.textKeys(el)
}

func (a *app) pickerRow(row ui.Element, selected func() bool) *ui.Signal[bool] {
	p := a.pal
	hover := ui.NewSignal(false)
	on := func() bool { a.uiChanges(); return selected() }
	row.OnHover(hover.Set).Style(style.Background(func() style.Color {
		if on() {
			return p.active
		}
		if hover.Get() {
			return p.hover
		}
		return style.Transparent
	}), hoverFade)
	ui.Watch(on, func(selected, _ bool) {
		if selected {
			row.ScrollIntoView(ui.ScrollIntoViewOptions{})
		}
	})
	return hover
}
