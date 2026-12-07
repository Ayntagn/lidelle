package main

import (
	"errors"
	"io/fs"
	"path/filepath"
	"slices"
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/git"
	"lidelle/internal/vfs"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// worktreePicker is the box that switches worktrees: the checkouts of the
// repository, the one open first, found by folder and branch, and
// the name typed, to create a worktree on a new branch of.
type worktreePicker struct {
	repoRoot string
	open     bool
	query    string
	sel      int
	loading  bool
	// head is the commit the work tree is at when the box opened, which a
	// worktree created starts from; "" before the first commit.
	head string
	// from names head for the row that creates a worktree: the branch checked
	// out when the box opened and its short hash, or the hash alone detached.
	from string
	// trees are those read when the box opened, the current one first;
	// names are what the query matches, the folder and branch of each.
	trees   []git.Worktree
	names   []string
	results []workspace.Match
	shown   string // the query the results are of
	stale   bool
}

// worktreeName is the name a worktree shows by: the folder it is in.
func worktreeName(t git.Worktree) string { return filepath.Base(t.Path) }

// openWorktreePicker shows the box of the worktrees, reading them and the
// commit HEAD is at in the background.
func (a *gitContext) openWorktreePicker() {
	if !a.live() || !a.git.canMutate() {
		return
	}
	r := a.git.repo
	if r == nil {
		return
	}
	w := &a.app.worktrees
	*w = worktreePicker{open: true, loading: true, repoRoot: r.Root}
	branch := ""
	if st := a.git.status; st != nil {
		branch = st.Branch
	}
	bg.Go(func() {
		trees, err := r.Worktrees()
		head := r.Head()
		a.app.post(func() {
			if !w.open || w.repoRoot != r.Root || a.git.repo != r {
				return
			}
			if err != nil {
				a.closeWorktreePicker()
				a.gitFailed(err)
				return
			}
			w.loading = false
			w.head = head
			w.from = git.ShortHash(head)
			if branch != "" {
				w.from = branch + " (" + w.from + ")"
			}
			// A bare repository is not a checkout to switch to.
			w.trees = slices.DeleteFunc(trees, func(t git.Worktree) bool { return t.Bare })
			slices.SortStableFunc(w.trees, func(x, y git.Worktree) int { return btoi(!x.Current) - btoi(!y.Current) })
			w.names = make([]string, len(w.trees))
			for i, t := range w.trees {
				w.names[i] = strings.TrimSpace(worktreeName(t) + " " + t.Branch)
			}
			w.stale = true
		})
	})
}

// closeWorktreePicker shuts the box and lets go of the worktrees it read.
func (a *gitContext) closeWorktreePicker() {
	a.app.worktrees = worktreePicker{}
	if a.app.focus != paneTerminal {
		a.app.focusColumn()
	}
}

// worktreeChoice is a row of the box: a worktree, or the name typed, to
// create one of.
type worktreeChoice struct {
	create string // the name of the branch to create a worktree on, "" for a worktree
	at     int    // the result shown, for a worktree
}

// worktreeChoices returns the rows of the box: the worktrees the query
// matches, preceded by creating one when the query names a branch and
// folder that are not taken yet.
func (a *gitContext) worktreeChoices() []worktreeChoice {
	w := &a.app.worktrees
	var out []worktreeChoice
	if name := strings.TrimSpace(w.query); !w.loading && name != "" && w.head != "" && validBranch(name) && !a.worktreeTaken(name) {
		out = append(out, worktreeChoice{create: name})
	}
	for i := range w.results {
		out = append(out, worktreeChoice{at: i})
	}
	return out
}

// worktreeTaken reports whether a branch or a folder of worktrees has the
// name, as a worktree made of it would need both new.
func (a *gitContext) worktreeTaken(name string) bool {
	w := &a.app.worktrees
	folder := strings.ReplaceAll(name, "/", "-")
	if slices.Contains(a.git.branches, name) {
		return true
	}
	for _, t := range w.trees {
		if t.Branch == name || worktreeName(t) == folder {
			return true
		}
	}
	return false
}

// chooseWorktree does what a row of the box does: switches to its
// worktree, or creates the worktree typed from the commit HEAD is at.
func (a *gitContext) chooseWorktree(ch worktreeChoice) {
	w := &a.app.worktrees
	if !a.live() || !a.git.canMutate() || !w.open || w.repoRoot != a.git.repo.Root {
		return
	}
	if ch.create != "" {
		base := w.head
		a.closeWorktreePicker()
		a.createWorktree(ch.create, base)
		return
	}
	if ch.at < 0 || ch.at >= len(w.results) {
		return
	}
	t := w.trees[w.results[ch.at].Index]
	a.closeWorktreePicker()
	if !t.Current {
		a.openWorktree(t.Path)
	}
}

// openWorktree switches the window to a worktree's folder, once it is
// found to be a folder. A folder that is gone is reported, not pruned:
// the branch stays checked out where it is.
func (a *gitContext) openWorktree(path string) {
	if !a.live() {
		return
	}
	if !a.app.online() {
		a.app.fail("%s", locales.NotConnectedTo(a.app.conn.Host))
		return
	}
	r := a.git.repo
	bg.Go(func() {
		var found error
		info, err := vfs.Stat(path)
		switch {
		case err != nil:
			found = err
		case !info.IsDir():
			found = errors.New(locales.ErrWorktreeNotFolder(path))
		}
		a.app.post(func() {
			// The window moved to another repository while the folder was read.
			if a.git.repo != r {
				return
			}
			if errors.Is(found, fs.ErrNotExist) {
				a.app.fail("%s", locales.WorktreeMissing(shortenHome(path)))
				return
			}
			if found != nil {
				a.gitFailed(found)
				return
			}
			a.app.switchFolder(path)
		})
	})
}

// createWorktree makes a worktree on a new branch from base, beside the
// main one, and switches to it. Once made, it stays made whatever happens
// to opening it.
func (a *gitContext) createWorktree(name, base string) {
	var path string
	var created error
	a.gitDo(locales.BusyCreatingWorktree(name), func(r *git.Repo) error {
		path, created = r.AddWorktree(name, base)
		return nil
	}, func() {
		var exists *git.WorktreeExists
		switch {
		case errors.As(created, &exists):
			a.app.fail("%s", locales.WorktreeExists(shortenHome(exists.Path)))
			return
		case created != nil:
			a.gitFailed(created)
			return
		}
		a.app.tell(note{message: locales.WorktreeCreated(shortenHome(path))})
		a.app.switchFolder(path)
	})
}

// worktreePickerView shows the box of the worktrees while it is open.
func (a *gitContext) worktreePickerView() {
	w := &a.app.worktrees
	if !w.open {
		return
	}
	p := a.app.pal
	type results struct {
		choices []worktreeChoice
		query   string
		loading bool
	}
	options := ui.NewMemoFunc(func() results {
		a.app.uiChanges()
		changed := w.stale || w.shown != w.query
		if changed {
			w.results = workspace.Fuzzy(w.names, strings.TrimSpace(w.query), len(w.names))
			w.shown, w.stale, w.sel = w.query, false, 0
		}
		choices := a.worktreeChoices()
		if changed && len(w.results) > 0 && len(choices) > len(w.results) &&
			strings.Contains(strings.ToLower(w.names[w.results[0].Index]), strings.ToLower(strings.TrimSpace(w.query))) {
			// Enter switches to the first match when its folder or branch has the
			// query as typed; a new name that only matches scattered letters, as
			// api does feature-login-page, creates.
			w.sel = 1
		}
		return results{choices, w.query, w.loading}
	}, func(a, b results) bool {
		return a.query == b.query && a.loading == b.loading && slices.Equal(a.choices, b.choices)
	})

	ui.Overlay(func() {
		back := a.app.dialogBack()
		back.Children(func() {
			box := a.app.floating(ui.Column().Style(s.Width(560), s.MaxWidth(s.Percent(92)), s.Margin(titleBarH+8, 0, 0, 0), s.Radius(10)), true).Style(s.Overflow(s.Clip)).
				Role(ui.RoleDialog).Label(locales.WorktreeSwitchLabel())
			box.Children(func() {
				ui.Row().Style(s.Padding(10, 14), s.Gap(10), s.Align(s.Center), s.BorderColor(p.border), s.BorderWidth(0, 0, 1, 0)).Children(func() {
					ui.Icon(iconFolderGit()).Style(s.FontSize(15), s.TextColor(p.muted))
					a.app.pickerInput("worktree-input", &w.query, locales.WorktreePlaceholder(), locales.WorktreeSwitchLabel(), &w.sel,
						func() int { return len(options.Get().choices) }, func(k ui.KeyEvent) bool {
							choices := options.Peek().choices
							if k.Mods != 0 || k.Key != ui.KeyEnter || w.sel < 0 || w.sel >= len(choices) {
								return false
							}
							ch := choices[w.sel]
							a.app.post(func() { a.chooseWorktree(ch) })
							return true
						}).Disabled(func() bool { a.app.uiChanges(); return !a.git.canMutate() })
				})
				ui.Dynamic(func() {
					choices := options.Get().choices

					switch {
					case len(choices) > 0:
						ui.ScrollView().Key("worktree-results").Style(s.MaxHeight(380), s.Padding(6)).Children(func() {
							for i, ch := range choices {
								a.worktreeRow(ch, i)
								if i == 0 && ch.create != "" && len(choices) > 1 {
									ui.Box().Style(s.Height(1), s.Background(p.border), s.Margin(4, 6))
								}
							}
						})
					case w.loading:
						ui.Text(locales.WorktreeReading()).Style(s.FontSize(13), s.TextColor(p.muted), s.Padding(12, 16))
					default:
						ui.Text(locales.WorktreeNoMatches()).Style(s.FontSize(13), s.TextColor(p.muted), s.Padding(12, 16))
					}
					// A local branch that no worktree has checked out cannot be made a
					// worktree now, so the box points to checking it out.
					if name := strings.TrimSpace(w.query); !w.loading && validBranch(name) && slices.Contains(a.git.branches, name) &&
						!slices.ContainsFunc(w.trees, func(t git.Worktree) bool { return t.Branch == name }) {
						ui.Text(locales.WorktreeBranchExists(name)).Style(s.FontSize(12), s.TextColor(p.faint), s.Padding(6, 16))
					}
					if !w.loading && w.head == "" {
						ui.Text(locales.WorktreeNoCommit()).Style(s.FontSize(12), s.TextColor(p.faint), s.Padding(6, 16))
					}
				})

				ui.DynamicOn(func() bool {
					a.app.uiChanges()
					choices := options.Get().choices
					return w.sel >= 0 && w.sel < len(choices) && choices[w.sel].create != ""
				}, func(create bool) {
					action := locales.QuickSwitchAction()
					if create {
						action = locales.QuickCreateAction()
					}
					a.app.quickFooter(false, action, locales.WorktreeTypeToCreate(), false, false)
				})

			})
			close := func() { a.closeWorktreePicker(); a.app.changed() }
			box.OnPressOutside(close)
			back.OverlayShortcut(0, ui.KeyEscape, close)
		})
	})
}

// worktreeRow is a row of the box of the worktrees: a worktree, with the
// characters the query matched in the accent color, a check by the one
// open, its branch, the short hash of its commit and its path; or the
// worktree to create.
func (a *gitContext) worktreeRow(ch worktreeChoice, i int) {
	w := &a.app.worktrees
	p := a.app.pal
	if ch.create != "" {
		row := ui.ButtonBase().Key("create").Style(s.Padding(5, 10), s.Gap(10), s.Radius(6), s.Justify(s.Start), s.Align(s.Center)).
			Label(locales.WorktreeCreateLabel(ch.create)).Disabled(!a.git.canMutate())
		a.app.pickerRow(row, func() bool { return i == w.sel })
		row.OnClick(func() {
			a.app.post(func() { a.chooseWorktree(ch) })
		})
		row.Style(hoverFade)
		row.Children(func() {
			ui.Icon(iconPlus()).Style(s.FontSize(14), s.TextColor(p.accent))
			ui.RichText(func() { ui.Text(locales.WorktreeCreatePrefix()); ui.Text(ch.create).Style(s.FontWeight(650)) }).Style(s.FontSize(13), s.TextColor(p.text), s.SingleLine(true), s.Shrink(1))
			ui.Spacer()
			ui.Text(locales.WorktreeFrom(w.from)).Style(s.FontSize(12), s.TextColor(p.faint), s.SingleLine(true), s.NoShrink(true))
		})
		return
	}
	t := w.trees[w.results[ch.at].Index]
	name := worktreeName(t)
	row := ui.ButtonBase().Key("worktree:"+t.Path).Style(s.Padding(5, 10), s.Gap(10), s.Radius(6), s.Justify(s.Start), s.Align(s.Center)).
		Label(name).Tooltip(shortenHome(t.Path)).Disabled(!a.git.canMutate())
	a.app.pickerRow(row, func() bool { return i == w.sel })
	row.OnClick(func() {
		a.app.post(func() { a.chooseWorktree(ch) })
	})
	row.Style(hoverFade)
	row.Children(func() {
		icon, col := iconFolderGit(), p.muted
		if t.Current {
			icon, col = iconCheck(), p.accent
		}
		ui.Icon(icon).Style(s.FontSize(14), s.TextColor(col))
		ui.Column().Style(s.Grow(1), s.MinWidth(0), s.Gap(2)).Children(func() {
			ui.Spans(matchSpans(name, w.results[ch.at].Positions, p)).Style(s.FontSize(13), s.SingleLine(true))
			// The branch, or the hash of a detached commit, which is not
			// shown twice.
			parts := []string{t.Branch, git.ShortHash(t.Head)}
			if t.Detached || t.Branch == "" {
				parts = []string{git.ShortHash(t.Head)}
			}
			parts = append(parts, shortenHome(t.Path))
			if t.Prunable {
				parts = append(parts, locales.WorktreeMissingHint())
			}
			if t.Locked {
				parts = append(parts, locales.WorktreeLockedHint())
			}
			ui.Text(strings.Join(parts, " • ")).Style(s.FontSize(12), s.TextColor(p.faint), s.SingleLine(true))
		})
	})
}
