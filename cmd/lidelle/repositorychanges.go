package main

import (
	"path/filepath"
	"slices"
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
	"lidelle/internal/git"
	"lidelle/locales"
)

type repositoryRowKind int

const (
	repositoryHeader repositoryRowKind = iota
	repositoryCommit
	repositoryClean
	repositoryEntry
)

const (
	repositoryHeaderHeight = float32(28)
	scmRowHeight           = float32(22)
)

// A shared list owns scrolling; each row retains its repository's selection,
// draft and command context. Keys include the root, including for equal paths.
type repositoryChangeRow struct {
	repo  *gitContext
	kind  repositoryRowKind
	at    int
	entry scmRow
	key   string
}

func (a *gitContext) changesExpanded() bool {
	if a.expanded != nil {
		return *a.expanded
	}
	return a.hasCommitControls()
}

func (a *app) repositoryChangeRows(contexts []*gitContext) []repositoryChangeRow {
	var rows []repositoryChangeRow
	for _, repo := range contexts {
		root := repo.git.repo.Root
		rows = append(rows, repositoryChangeRow{repo: repo, kind: repositoryHeader, key: root + ":header"})
		if !repo.changesExpanded() {
			continue
		}
		view := repo.changesContext()
		rows = append(rows, repositoryChangeRow{repo: view, kind: repositoryCommit, key: root + ":input"})
		changes := view.scmRows()
		if len(changes) == 0 && repo.git.status != nil {
			rows = append(rows, repositoryChangeRow{repo: view, kind: repositoryClean, key: root + ":clean"})
		}
		for i, r := range changes {
			rows = append(rows, repositoryChangeRow{repo: view, kind: repositoryEntry, at: i, entry: r, key: root + ":" + r.key})
		}
	}
	return rows
}

func (a *app) scmRepositories() []*gitContext {
	contexts := a.rootRepositoryList()
	if contexts[0].git.repo == nil && len(contexts) > 1 {
		return contexts[1:]
	}
	return contexts
}

func (a *app) scmView() {
	c := ui.Current()
	ui.DynamicOn(func() *gitContext {
		a.uiChanges()
		contexts := a.scmRepositories()
		if len(contexts) == 1 {
			return contexts[0]
		}
		return nil
	}, func(single *gitContext) {
		if single != nil {
			single.scm.section = scmFull
			single.scmView()
			return
		}
		body := ui.Column().Key("repositories").Style(s.Grow(1), s.MinHeight(0))
		size := body.Size()
		height := func() float32 {
			if h := size.Get().Height; h > 0 {
				return h
			}
			return max(c.Size().Get().Height-100, 1)
		}
		body.Children(func() {
			changes := ui.Column().Key("repository-changes-pane").Style(s.NoShrink(true), s.MinHeight(0),
				s.Dynamic(func() s.Attr {
					a.uiChanges()
					h, ratio := height(), a.window.ScmChangesRatio
					if ratio <= 0 {
						return s.MaxHeight(h / 2)
					}
					minimum := min(float32(100), h/3)
					return s.Height(clamp(h*ratio, minimum, h-minimum))
				}))
			changes.Children(func() {
				ui.Text(strings.ToUpper(locales.GroupChanges())).Style(s.FontSize(11), s.FontWeight(600), s.LetterSpacing(0.4), s.TextColor(a.pal.muted), s.Height(24), s.Padding(4, 10), s.NoShrink(true))
				a.repositoryChanges()
			})
			ui.Column().Key("history").Style(s.Height(0), s.Grow(1), s.MinHeight(0), s.BorderColor(a.pal.border), s.BorderWidth(1, 0, 0, 0)).Children(func() {
				ui.DynamicOn(func() *gitContext { a.uiChanges(); return a.repository() }, func(ctx *gitContext) {
					ctx.scm.section = scmHistory
					ctx.scmList()
				})
				a.splitter(edgeTop, func(delta float32) {
					h := height()
					minimum := min(float32(100), h/3)
					a.window.ScmChangesRatio = clamp((changes.Bounds().H+delta)/h, minimum/h, 1-minimum/h)
					a.changed()
				}).Label(locales.ScmResizeChanges())
			})
		})
	})
}

func (a *app) repositoryChanges() {
	ui.Box().Style(s.Grow(1), s.MinHeight(0)).Children(a.repositoryChangeList)
}

func (a *app) repositoryChangeList() {
	state := &a.repositories
	rows := ui.NewSignalFunc([]repositoryChangeRow(nil), slices.Equal)
	choice, scroll := ui.NewSignal(""), ui.NewScrollState()
	headers := make(map[string]ui.Element)
	list := ui.List(rows, func(r repositoryChangeRow) string { return r.key }, func(r repositoryChangeRow, row ui.ListRow) {
		if r.kind == repositoryHeader || r.kind == repositoryEntry && r.entry.header {
			el := row.Element()
			headers[r.key] = el
			ui.OnCleanup(func() {
				if headers[r.key] == el {
					delete(headers, r.key)
				}
			})
		}
		switch r.kind {
		case repositoryHeader:
			ui.Box().Style(s.Width(s.Fill), s.Height(repositoryHeaderHeight)).Children(r.repo.repositoryHeader)
		case repositoryCommit:
			r.repo.scmActivity()
			r.repo.scmCommitControls()
		case repositoryClean:
			ui.Text(locales.DiffNoChanges()).Style(s.FontSize(12), s.TextColor(a.pal.muted), s.Padding(4, 14, 12, 14))
		case repositoryEntry:
			ui.Box().Style(s.Width(s.Fill), s.Height(scmRowHeight), s.Padding(0, 6)).Children(func() {
				switch rr := r.entry; {
				case rr.header:
					r.repo.scmHeader(rr)
				case rr.dir != "":
					r.repo.scmFolder(rr)
				default:
					r.repo.scmFile(rr)
				}
			})
		}
	}).Select(choice).Header(func(r repositoryChangeRow) bool { return r.kind == repositoryHeader }).
		RowLabel(func(r repositoryChangeRow) string {
			if r.kind == repositoryEntry {
				return r.repo.scmRowLabel(r.entry)
			}
			return r.repo.label()
		}).OnActivate(func(r repositoryChangeRow) {
		if r.kind == repositoryEntry {
			r.repo.activateScmRow(r.entry)
			a.changed()
		}
	}).Style(s.Grow(1), s.MinHeight(0))
	list.SelectionColor(a.pal.chrome).SelectionTextColor(a.pal.text)
	state.changes = list
	out := list.Element.Key("repository-changes").TrackScroll(scroll)
	a.repositoryGroupHeader(list, rows, scroll, headers)
	showChoice := func(i int) {
		inset := repositoryHeaderHeight + scmRowHeight
		list.Reveal(i, -inset, inset+scmRowHeight)
	}
	active := func() (*gitContext, []scmRow) {
		i := state.row
		items := rows.Peek()
		ctx := a.repository().changesContext()
		if i >= 0 && i < len(items) {
			r := items[i]
			ctx = r.repo.changesContext()
			if r.kind == repositoryEntry {
				ctx.scm.row = r.at
			} else {
				ctx.scm.row = -1
			}
		}
		return ctx, ctx.scmRows()
	}
	reveal := func(ctx *gitContext, at int) {
		for i, r := range rows.Peek() {
			if r.repo.git == ctx.git && r.kind == repositoryEntry && r.at == at {
				state.row = i
				choice.Set(r.key)
				showChoice(i)
				return
			}
		}
	}
	out.OnKey(func(k ui.KeyEvent) bool {
		ctx, items := active()
		if ctx.scmListKey(k, items, func(i int) { reveal(ctx, i) }) {
			a.changed()
			return true
		}
		return false
	}).ObserveInput(func(ev ui.InputEvent) {
		if ev.Kind != ui.InputCommand {
			return
		}
		ctx, items := active()
		if ctx.scmInput(ev, items) {
			ctx.applyScmSelectAll(items)
			reveal(ctx, ctx.scm.row)
			a.changed()
		}
	})
	indexOf := func(items []repositoryChangeRow, key string) int {
		return slices.IndexFunc(items, func(r repositoryChangeRow) bool { return r.key == key })
	}
	ui.Watch(a.uiChanges, func(_, _ uint64) {
		items := a.repositoryChangeRows(a.scmRepositories())
		rows.Set(items)
		if state.cursor != "" {
			state.row = indexOf(items, state.cursor)
			state.cursor = ""
			if state.row >= 0 {
				showChoice(state.row)
			}
		} else {
			state.row = indexOf(items, choice.Peek())
		}
		if state.row >= 0 {
			choice.Set(items[state.row].key)
		} else {
			choice.Set("")
		}
		if a.focusSCM {
			a.focusSCM = false
			out.Focus()
		}
	})
	ui.Watch(choice.Get, func(key, _ string) {
		items := rows.Peek()
		i := indexOf(items, key)
		if i == state.row {
			return
		}
		state.row = i
		if i >= 0 && items[i].kind == repositoryEntry {
			r := items[i]
			r.repo.scm.row = r.at
			if r.entry.file() {
				r.repo.selectScmRow(r.at, 0)
				showChoice(i)
			}
		}
		a.changed()
	})
	ui.OnCleanup(func() {
		if state.changes == list {
			state.changes = nil
		}
	})
}

// repositoryGroupHeader pins the change group below the pinned repository
// while its rows scroll, and moves it away as the next group reaches it.
func (a *app) repositoryGroupHeader(list *ui.ListElement[repositoryChangeRow, string], rows *ui.Signal[[]repositoryChangeRow], scroll *ui.ScrollState, headers map[string]ui.Element) {
	type pin struct {
		row    repositoryChangeRow
		offset float32
	}
	size := list.Element.Size()
	position := ui.NewMemo(func() pin {
		scroll.Y()
		size.Get()
		items := rows.Get()
		first, _ := list.Visible()
		viewport := list.Bounds()
		if first < 0 || first >= len(items) || viewport.H <= 0 {
			return pin{}
		}
		repo, group := items[first].repo.git, -1
		isGroup := func(r repositoryChangeRow) bool { return r.kind == repositoryEntry && r.entry.header }
		for i := first; i >= 0 && items[i].repo.git == repo; i-- {
			if isGroup(items[i]) {
				group = i
				break
			}
		}
		top := viewport.Y + repositoryHeaderHeight
		for i := first + 1; i < len(items) && items[i].repo.git == repo; i++ {
			r := items[i]
			if bounds := headers[r.key].Bounds(); isGroup(r) && bounds.H > 0 && bounds.Y <= top {
				group = i
			}
		}
		if group < 0 {
			return pin{}
		}
		offset := float32(0)
		for i := group + 1; i < len(items); i++ {
			if bounds := headers[items[i].key].Bounds(); bounds.H > 0 {
				offset = min(offset, bounds.Y-top-scmRowHeight)
			}
		}
		if offset <= -scmRowHeight {
			return pin{}
		}
		return pin{items[group], offset}
	})
	ui.DynamicOn(func() repositoryChangeRow { return position.Get().row }, func(r repositoryChangeRow) {
		if r.repo == nil {
			return
		}
		ui.Box().Key("pinned-group:"+r.key).Style(s.Position(s.Absolute), s.Top(repositoryHeaderHeight), s.Left(0), s.Right(0), s.Height(scmRowHeight), s.Overflow(s.Clip)).Children(func() {
			ui.Box().Style(s.Position(s.Absolute), s.Top(func() float32 { return position.Get().offset }), s.Left(0), s.Right(0), s.Height(scmRowHeight), s.Padding(0, 6)).Children(func() {
				r.repo.scmHeader(r.entry).Role(ui.RoleButton).Label(r.repo.label() + " · " + groupName(r.entry.group))
			})
		})
	})
}

// Clicking the name or background toggles changes and selects history. The
// arrow and other controls keep their own actions without a second row click.
func (a *gitContext) repositoryHeader() {
	p := a.app.pal
	root := a.git.repo.Root
	name := a.label()
	selected := func() bool { a.app.uiChanges(); return a.app.repositories.selected == root }
	head := ui.Row().Key("repository-header").Style(s.Width(s.Fill), s.Height(repositoryHeaderHeight), s.Padding(0, 6), s.Gap(2), s.Align(s.Center),
		s.Background(func() s.Color {
			if selected() {
				return p.accent.Alpha(0.05).Over(p.chrome)
			}
			return p.chrome
		}), s.Hover(s.Background(p.hover)), hoverFade)
	toggle := func() {
		open := !a.changesExpanded()
		a.expanded = &open
		a.app.changed()
	}
	selectAndToggle := func() {
		toggle()
		a.app.selectRepository(root)
		a.app.changed()
	}
	head.OnClick(selectAndToggle)
	size := head.Size()
	width := func() float32 { return size.Get().Width }
	head.Children(func() {
		ui.Show(selected, func() {
			ui.Box().Key("selected-repository").Style(s.Position(s.Absolute), s.Left(0), s.Top(5), s.Bottom(5), s.Width(2), s.Radius(1), s.Background(p.accent))
		})
		arrow := ui.ButtonBase().Key("expand").Style(s.Width(20), s.Height(24)).Label(locales.ScmToggleRepository(name))
		arrow.Children(func() {
			ui.DynamicOn(func() bool { a.app.uiChanges(); return a.changesExpanded() }, func(open bool) {
				chevron(open).Style(s.FontSize(12), s.TextColor(p.muted))
			})
		})
		arrow.OnClick(func() {
			toggle()
		})
		selectRepo := ui.ButtonBase().Key("select").Style(s.Height(24), s.Grow(1), s.Shrink(1), s.MinWidth(20), s.Gap(4), s.Align(s.Center), s.Justify(s.Start)).Label(locales.ScmSelectRepository(name)).Tooltip(root)
		selectRepo.Children(func() {
			ui.Text(name).Style(s.FontSize(12), s.FontWeight(600), s.TextColor(p.text), s.SingleLine(true), s.Shrink(1))
			if dir := filepath.Dir(a.relativeRoot()); dir != "." {
				ui.Show(func() bool { return width() >= 300 }, func() {
					ui.Text(filepath.ToSlash(dir)).Style(s.FontSize(10.5), s.TextColor(p.faint), s.SingleLine(true), s.Shrink(100))
				})
			}
		})
		selectRepo.OnClick(selectAndToggle)
		a.scmWorktreeButton(true)
		a.scmBranchButton(true)
		// The menu keeps every remote action available in a narrow sidebar.
		ui.Show(func() bool { return width() >= 360 }, a.scmActions)
		ui.ButtonBase().Key("more").Style(s.Width(20), s.Height(24)).Label(locales.ScmMoreActions()).
			Children(func() {
				ui.Icon(iconMore()).Style(s.FontSize(13), s.TextColor(p.muted))
			}).Menu(a.scmMenu)
	})
}

func submoduleDescription(e git.Entry, staged bool) string {
	var state []string
	if staged || len(e.Sub) == 4 && e.Sub[1] == 'C' {
		state = append(state, locales.ScmSubmoduleCommit())
	}
	if !staged && e.Dirty() {
		state = append(state, locales.ScmSubmoduleDirty())
	}
	return strings.Join(state, " · ")
}
