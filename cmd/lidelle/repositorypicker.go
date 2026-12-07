package main

import (
	"path/filepath"
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"lidelle/locales"
)

type scmSection int

const (
	scmFull scmSection = iota
	scmChanges
	scmHistory
)

type repositoryPicker struct {
	open  bool
	query string
	sel   int
}

func (a *app) selectRepository(root string) {
	if root != "" && a.repositoryForRoot(root).git.repo == nil {
		return
	}
	a.repositories.selected = root
	a.repositories.picker.open = false
	a.invalidate()
}

func (a *app) openRepositoryPicker() {
	a.repositories.picker = repositoryPicker{open: true}
}

func (a *app) repositoryLabel() string {
	label := a.repository().label()
	if a.repositories.selected == "" {
		label += " · " + locales.RepositoryAutomatic()
	}
	return label
}

// The picker controls history and window Git commands. Commit boxes in the
// changes sections always retain the repository named by their own header.
func (a *app) repositoryButton(status bool) {
	ctx := a.repository()
	if ctx.git.repo == nil || len(a.repositories.contexts) < 2 {
		return
	}
	label := func() string { a.uiChanges(); return a.repositoryLabel() }
	tip := locales.RepositorySelect()
	b := ui.ButtonBase().Key("repository-picker").Style(s.Height(20), s.Padding(0, 5), s.Gap(4), s.Radius(4), s.Align(s.Center)).Label(tip).Tooltip(tip)
	fg := a.pal.muted
	if status {
		b.Label(tip + " " + ctx.label())
		fg = a.pal.statusFg
	}
	b.Style(s.Hover(s.Background(a.pal.hover)), hoverFade)
	b.Children(func() {
		ui.Icon(iconFolder()).Style(s.FontSize(12), s.TextColor(fg))
		ui.Text(label).Style(s.FontSize(11), s.TextColor(fg), s.SingleLine(true), s.Shrink(1))
	})
	b.OnClick(func() {
		a.post(a.openRepositoryPicker)
	})
}

func (a *app) repositoryChoices() []string {
	// Either slash finds a repository, whichever its root is spelled with.
	query := filepath.ToSlash(strings.ToLower(strings.TrimSpace(a.repositories.picker.query)))
	var roots []string
	if query == "" || strings.Contains(strings.ToLower(locales.RepositoryAutomatic()), query) {
		roots = append(roots, "")
	}
	for _, ctx := range a.rootRepositoryList() {
		if ctx.git.repo != nil && (query == "" || strings.Contains(filepath.ToSlash(strings.ToLower(ctx.git.repo.Root)), query)) {
			roots = append(roots, ctx.git.repo.Root)
		}
	}
	return roots
}

func (a *app) repositoryPickerView() {
	ui.Show(func() bool { a.uiChanges(); return a.repositories.picker.open }, a.repositoryPickerOverlay)
}

func (a *app) repositoryPickerOverlay() {
	pick := &a.repositories.picker
	if !pick.open {
		return
	}
	roots := pickerItems(a, &pick.query, &pick.sel, a.repositoryChoices)
	p := a.pal
	ui.Overlay(func() {
		back := a.dialogBack()
		back.Children(func() {
			box := a.floating(ui.Column().Style(s.Width(560), s.MaxWidth(s.Percent(92)), s.Margin(titleBarH+8, 0, 0, 0), s.Radius(10)), true).Style(s.Overflow(s.Clip)).Role(ui.RoleDialog).Label(locales.RepositorySelect())
			box.Children(func() {
				ui.Row().Style(s.Padding(10, 14), s.BorderColor(p.border), s.BorderWidth(0, 0, 1, 0)).Children(func() {
					a.pickerInput("repository-input", &pick.query, locales.RepositorySelect(), locales.RepositorySelect(), &pick.sel,
						func() int { return len(roots.Get()) }, func(k ui.KeyEvent) bool {
							if root, ok := pickItemAt(roots.Peek(), pick.sel); k.Key == ui.KeyEnter && k.Mods == 0 && ok {
								a.post(func() { a.selectRepository(root) })
								return true
							}
							return false
						})
				})
				ui.ScrollView().Key("repository-results").Style(s.MaxHeight(380), s.Padding(6)).Children(func() {
					ui.Dynamic(func() {
						for i, root := range roots.Get() {
							label, detail := locales.RepositoryAutomatic(), locales.RepositoryFollowEditor()
							if root != "" {
								label = filepath.Base(root)
								detail = root
							}
							b := ui.ButtonBase().Key("repository:"+root).Style(s.Width(s.Fill), s.Padding(7, 10), s.Radius(5)).Label(label + " " + detail)
							a.pickerRow(b, func() bool { return i == pick.sel })
							b.Children(func() {
								ui.Column().Style(s.Width(s.Fill), s.Gap(3)).Children(func() {
									ui.Row().Style(s.Gap(8), s.Align(s.Center)).Children(func() {
										ui.Icon(iconFolder()).Style(s.FontSize(13), s.TextColor(p.muted))
										ui.Text(label).Style(s.FontSize(13), s.TextColor(p.text), s.SingleLine(true))
										if a.repositories.selected == root {
											ui.Icon(iconCheck()).Style(s.FontSize(12), s.TextColor(p.accent))
										}
									})
									ui.Text(detail).Style(s.FontSize(11), s.TextColor(p.muted), s.SingleLine(true), s.Shrink(1))
								})
							})
							b.OnClick(func() {
								a.post(func() { a.selectRepository(root) })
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

// changesContext keeps file selection separate from the history/panel state.
// The canonical scmState is always the one used by panel commands and reads.
func (a *gitContext) changesContext() *gitContext {
	if len(a.app.repositories.contexts) < 2 || a.scm == a.changesUI {
		return a
	}
	if a.changesView == nil {
		a.changesUI = &scmState{section: scmChanges}
		a.changesView = &gitContext{app: a.app, git: a.git, identity: a.identity, scm: a.changesUI, changesUI: a.changesUI}
	}
	return a.changesView
}

func (a *gitContext) hasCommitControls() bool {
	return a.changeCount() > 0 || a.git.amend || a.git.writing != nil || a.git.status != nil && a.git.status.Op != ""
}
