package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/internal/vfs"
	"lidelle/locales"
)

// sidebar is the Explorer or another workspace view selected by its switches.
func (a *app) sidebar() {
	p := a.pal
	hover := ui.NewSignal(false)
	sb := ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color {
			a.uiChanges()
			if a.showsSidebarVibrancy() {
				return a.pal.chrome.Alpha(0.25)
			}
			return a.pal.chrome
		})).OnHover(hover.Set)
	view := func() string {
		a.uiChanges()
		return a.sidebarPage()
	}
	sb.Children(func() {
		ui.Row().Style(style.Height(34), style.Padding(0, 6, 0, 8), style.Gap(2), style.Align(style.Center)).Children(func() {
			ui.Show(func() bool { return view() != "no-folder" }, func() {
				a.sidebarSwitch(iconFiles(), a.withKey(locales.SidebarExplorer(), "view.explorer"), func() bool { return view() == "" }, nil, a.showExplorer)
				a.sidebarSwitch(iconSearch(), a.withKey(locales.SidebarSearch(), "edit.findInFiles"), func() bool { return view() == "search" }, nil, func() { a.showSearch(false) })
				a.sidebarSwitch(iconBranch(), a.withKey(locales.SidebarScm(), "view.scm"), func() bool { return view() == "git" }, func() int {
					a.uiChanges()
					return a.changeCount()
				}, a.showSourceControl)
				ui.Show(func() bool { return view() == "github" || a.hasGitHub() }, func() {
					a.sidebarSwitch(iconGitHub(), a.withKey(locales.SidebarGitHub(), "view.github"), func() bool { return view() == "github" }, func() int {
						a.uiChanges()
						return a.githubCount()
					}, a.showGitHub)
				})
				ui.Show(func() bool { a.uiChanges(); return a.hasSessions() }, func() {
					a.sidebarSwitch(iconClock(), a.withKey(locales.CmdViewSessions(), "view.sessions"), func() bool { return view() == "sessions" }, nil, a.showSessions)
				})
				a.pluginSwitches()
			})
			size, spacing := p.titleLook(11, titleSpacing)
			ui.Text(func() string {
				page, hovered := view(), hover.Get()
				return a.sidebarTitle(page, hovered, size, spacing)
			}).Style(style.FontSize(size), style.FontWeight(600), style.LetterSpacing(spacing), style.TextColor(p.muted), style.Grow(1), style.Padding(0, 0, 0, 6), style.SingleLine(true))
			type titleView struct {
				page  string
				hover bool
				repo  *gitContext
			}
			ui.DynamicOn(func() titleView {
				page := view()
				k := titleView{page: page, hover: (page == "search" || page == "github") && hover.Get()}
				if page == "git" {
					k.repo = a.repository()
				}
				return k
			}, func(k titleView) {
				switch k.page {
				case "git":
					k.repo.scmTitleActions()
				case "search":
					a.searchTitleActions(k.hover)
				case "github":
					a.githubTitleActions(k.hover)
				case "sessions":
					a.sessionsTitleActions()
				}
			})
		})
		ui.Column().Style(style.Grow(1), style.MinHeight(0)).Children(func() {
			ui.DynamicOn(view, func(page string) {
				switch page {
				case "no-folder":
					a.noFolder()
				case "git":
					a.scmView()
				case "search":
					a.searchView()
				case "sessions":
					a.sessionsView()
				case "github":
					a.githubView()
				case "":
					a.explorerView(hover)
				default:
					a.pluginSidebar()
				}
			})
		})
	})
}

func (a *app) sidebarPage() string {
	if a.root == "" {
		return "no-folder"
	}
	view := a.window.SidebarView
	switch view {
	case "sessions":
		if !a.hasSessions() {
			return ""
		}
	case "github":
		if ctx := a.repository(); ctx.githubKnown() && !ctx.onGitHub() {
			return ""
		}
	case "git", "search":
	default:
		return a.pluginSidebarView()
	}
	return view
}

func (a *app) sidebarTitle(page string, hovered bool, size, spacing float32) string {
	title, short, actions := locales.SidebarTitleExplorer(), "", 0
	switch page {
	case "git":
		title, short = locales.SidebarTitleScm(), locales.SidebarTitleScmShort()
		if a.repository().git.repo != nil {
			actions = 1
		}
	case "search":
		title = locales.SidebarTitleSearch()
		if hovered {
			actions = 3
		}
	case "sessions":
		title, actions = locales.SidebarTitleSessions(), 1
		if a.sessions.archived {
			title, short = locales.SidebarTitleSessionsArchived(), locales.SidebarTitleSessionsArchivedShort()
		}
	case "github":
		title = locales.SidebarTitleGitHub()
		if hovered {
			actions = 3
		}
	case "", "no-folder":
	default:
		title = a.pluginSidebarTitle()
	}
	room := a.window.SidebarWidth - 21 - float32(actions)*28
	if a.root != "" {
		n := float32(3 + len(pluginSlots()))
		if a.hasSessions() {
			n++
		}
		if page == "github" || a.hasGitHub() {
			n++
		}
		room -= n*26 + (n-1)*3
	}
	p := a.pal
	return fitTitle(p.title(title), p.title(short), room, size, spacing)
}

func (a *app) explorerView(hover *ui.Signal[bool]) {
	c := ui.Current()
	p := a.pal
	files := ui.NewSignal(a.files)
	type projection struct {
		open []string
		key  struct {
			root, query, active, reveal string
			treeGen, indexGen           int
			compact                     bool
		}
	}
	ui.WatchFunc(func() projection {
		a.uiChanges()
		var next projection
		next.key.root, next.key.query = a.root, a.filter.query
		next.key.active, next.key.reveal = a.activeFile(), a.selectInTree
		next.key.treeGen, next.key.indexGen = a.tree.Gen(), a.indexGen
		next.key.compact = a.settings.ExplorerCompactFolders
		next.open = files.Get().Open.Keys()
		slices.Sort(next.open)
		return next
	}, func(_, _ projection) {
		a.syncExplorerFilter()
		files.Set(a.files)
		a.refreshExplorer(c.Now())
	}, func(a, b projection) bool { return a.key == b.key && slices.Equal(a.open, b.open) })
	head := ui.Row().Style(style.Height(24), style.Padding(0, 6, 0, 16), style.Gap(2), style.Align(style.Center)).
		ContextMenu(func(m *ui.Menu) {
			m.Item(locales.CmdViewCompactFolders()).Checked(a.settings.ExplorerCompactFolders).OnClick(func() {
				a.toggleCompactFolders()
				a.changed()
			})
		})
	over := a.explorerDropTarget(head, func() string { return a.root })
	head.Style(style.Radius(4), style.Background(func() style.Color {
		a.uiChanges()
		if over.Get() || a.rootMoveOver {
			return p.accent.Alpha(0.16)
		}
		return style.Transparent
	}))
	head.Children(func() {
		size, spacing := float32(11), float32(0.4)
		if p.sentence {
			size, spacing = 12, 0
		}
		ui.Text(func() string {
			a.uiChanges()
			name := filepath.Base(a.root)
			if !p.sentence {
				name = strings.ToUpper(name)
			}
			return name
		}).Style(style.FontSize(size), style.FontWeight(700), style.LetterSpacing(spacing), style.TextColor(p.text), style.SingleLine(true), style.Grow(1))
		ui.Show(func() bool {
			a.uiChanges()
			return hover.Get() || a.filesView.FocusWithin()
		}, func() {
			a.iconButton(iconFilePlus(), locales.NewFileEllipsis(), false).OnClick(func() {
				a.askNewEntry(a.targetDir(), false)
				a.changed()
			})
			a.iconButton(iconFolderPlus(), locales.NewFolderEllipsis(), false).OnClick(func() {
				a.askNewEntry(a.targetDir(), true)
				a.changed()
			})
			a.iconButton(iconRefresh(), locales.RefreshExplorer(), false).OnClick(func() {
				a.tree.Refresh()
				a.indexRead.Invalidate()
				a.changed()
			})
			ui.Show(func() bool { a.uiChanges(); return a.canRevealExplorerPath(a.activeFile()) }, func() {
				a.iconButton(iconFileSearch(), a.withKey(locales.CmdViewRevealExplorer(), "view.revealExplorer"), false).OnClick(func() {
					a.post(a.revealActiveInExplorer)
				})
			})
			a.iconButton(iconCollapse(), a.withKey(locales.CmdViewCollapseExplorer(), "view.collapseExplorer"), false).OnClick(func() {
				a.post(a.collapseExplorer)
			})
		})
	})
	ui.Show(func() bool {
		a.uiChanges()
		return a.filter.previous == nil && a.tree.Loaded(a.root) && len(a.tree.Children(a.root)) == 0
	}, a.emptyFolder)
	ui.Show(func() bool {
		a.uiChanges()
		return a.conn != nil && !a.tree.Loaded(a.root) && a.filter.previous == nil
	}, func() {
		ui.Column().Style(style.Grow(1)).Children(a.remoteTreeWaits)
	}, func() {
		ui.Show(func() bool {
			a.uiChanges()
			f := &a.filter
			return f.previous != nil && len(f.projection.children[a.root]) == 0 && a.tree.Loaded(a.root) && !a.indexRead.Running()
		}, func() {
			ui.Text(locales.ExplorerNoFilterMatches()).Style(style.FontSize(12), style.TextColor(p.muted), style.Padding(8, 16))
		})
		ui.DynamicOn(files.Get, a.fileTree)
	})
	a.explorerFilterFooter()
}

// emptyFolder is what the explorer shows of a folder with no files yet,
// with buttons that make the first, as noFolder is for no folder.
func (a *app) emptyFolder() {
	p := a.pal
	ui.Column().Key("empty-folder").Style(style.Padding(28, 20, 8, 20), style.Gap(8), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		popUp(ui.Box().Key("badge").Style(style.Width(44), style.Height(44)).Style(style.Radius(22), style.Background(p.text.Alpha(0.06)), style.Justify(style.Center), style.Align(style.Center))).Children(func() {
			ui.Icon(iconFolderOpen()).Style(style.FontSize(20), style.TextColor(p.muted))
		})
		ui.Text(locales.FolderEmpty()).Style(style.FontSize(13), style.FontWeight(600), style.TextColor(p.text), style.Margin(4, 0, 0, 0))
		ui.Text(locales.FolderEmptyDetail()).
			Style(style.FontSize(12), style.TextColor(p.muted), style.TextAlign(style.Center), style.LineHeight(1.45))
		ui.Box().Style(style.Height(4))
		ui.PrimaryButton(locales.NewFileEllipsis()).Style(style.Width(style.Fill)).OnClick(func() {
			a.askNewEntry(a.root, false)
		})
		ui.Button(locales.NewFolderEllipsis()).Style(style.Width(style.Fill)).OnClick(func() {
			a.askNewEntry(a.root, true)
		})
	})
}

// titleSpacing is the letter spacing of the sidebar's title; treeStep is
// how far each level of a tree indents, the Explorer's and Source
// Control's, as tight as VS Code's.
const (
	titleSpacing = 0.6
	explorerRowH = 21
	treeStep     = 8
)

// fitTitle returns the sidebar's title, or its short form when the title
// would not fit in room, as the sidebar is narrow or the buttons beside it
// are many: cut short, it would read as neither. It is of a size and a
// letter spacing.
func fitTitle(title, short string, room, size, spacing float32) string {
	if short == "" {
		return title
	}
	w := ui.ShapeText(title, style.Of(style.FontSize(size), style.FontWeight(600)), 0).Width
	if w+spacing*float32(len(title)) <= room {
		return title
	}
	return short
}

// sidebarSwitch is a button at the top of the sidebar that shows a view
// of it, with a count of what it has when count is more than 0.
func (a *app) sidebarSwitch(icon *ui.SVG, label string, on func() bool, count func() int, show func()) {
	p := a.pal
	hover := ui.NewSignal(false)
	b := ui.ButtonBase().Key(label).Style(style.Width(26), style.Height(24), style.Radius(5), style.Justify(style.Center), style.Align(style.Center),
		style.Hover(style.Background(p.hover)), hoverFade).Label(label).OnHover(hover.Set)
	pressPose(b)
	b.Children(func() {
		ui.Show(on, func() {
			ui.Box().Key("on").Style(style.Position(style.Absolute), style.Left(0), style.Right(0), style.Top(0), style.Bottom(0), style.Radius(5), style.Background(p.active))
		})
		ui.Icon(icon).Style(style.FontSize(14), style.TextColor(func() style.Color {
			if on() || hover.Get() {
				return p.text
			}
			return p.muted
		}))
		if count != nil {
			ui.Show(func() bool { return count() > 0 }, func() {
				ui.Text(func() string {
					if n := count(); n <= 99 {
						return fmt.Sprint(n)
					}
					return "99+"
				}).Key("count").Style(style.Position(style.Absolute), style.Top(-2), style.Right(-3), style.FontSize(9), style.FontWeight(600), style.Padding(0, 3), style.Radius(6), style.MinWidth(13), style.TextAlign(style.Center), style.Background(p.fill), style.TextColor(p.fillText), dotPop).
					ContentTransition(ui.ContentTransition{Numeric: true})
			})
		}
	})
	b.OnClick(func() {
		show()
		a.changed()
	})
}

func (a *app) noFolder() {
	p := a.pal
	// As source control shows a folder without a repository.
	ui.Column().Style(style.Padding(28, 20, 16, 20), style.Gap(8), style.Align(style.Center)).Children(func() {
		popUp(ui.Box().Key("badge").Style(style.Width(44), style.Height(44)).Style(style.Radius(22), style.Background(p.text.Alpha(0.06)), style.Justify(style.Center), style.Align(style.Center))).Children(func() {
			ui.Icon(iconFolderOpen()).Style(style.FontSize(20), style.TextColor(p.muted))
		})
		ui.Text(locales.NoFolderOpen()).Style(style.FontSize(13), style.FontWeight(600), style.TextColor(p.text), style.Margin(4, 0, 0, 0))
		ui.Text(locales.NoFolderDetail()).
			Style(style.FontSize(12), style.TextColor(p.muted), style.TextAlign(style.Center), style.LineHeight(1.45))
		ui.Box().Style(style.Height(4))
		ui.PrimaryButton(locales.OpenFolder()).Style(style.Width(style.Fill)).OnClick(func() {
			a.chooseFolder()
		})
		if remoteSupported {
			ui.Button(locales.CmdRemoteConnect()).Key("no-folder-remote").Style(style.Width(style.Fill)).OnClick(func() { a.openRemotePicker(); a.changed() })
		}
	})
}

// refreshExplorer projects the loaded filesystem, keeping the selected path as
// compact folder chains and directory contents change.
func (a *app) refreshExplorer(now time.Time) {
	f := a.files
	activePath := a.activeFile()
	if activePath != a.treeSynced {
		a.treeSynced = activePath
		if activePath != "" && (activePath == a.root || !remote.Contains(a.root, activePath)) {
			a.fileRow, a.selectInTree = -1, ""
		}
		a.revealInTree(activePath)
	}
	chosen := a.explorerChoice()
	wasCompact := a.explorer.compact
	view := a.explorerRows()
	f.paths = f.paths[:0]
	clear(f.indices)
	var visit func([]string)
	visit = func(paths []string) {
		for _, path := range paths {
			f.indices[path] = len(f.paths)
			f.paths = append(f.paths, path)
			if f.Open.PeekHas(path) && a.explorerIsDir(path) {
				visit(view.children(path))
			}
		}
	}
	visit(view.roots)
	a.explorer = view
	a.treeOpening.note(f.Open, now)

	selection := chosen
	if a.selectInTree != "" {
		if path := view.members[a.selectInTree]; path != "" {
			selection = path
			f.reveal.Set(path)
			a.selectInTree = ""
			a.clearExplorerSelection()
		}
	} else if row, exists := view.rows[chosen]; a.explorerIsDir(chosen) && (wasCompact || view.compact) && (!exists || !row.visible) {
		selection = view.selection(chosen)
	}
	a.fileRow = a.explorerRowOf(selection)
	a.pruneExplorerSelection(view)
	f.choice.Set(a.explorerChoice())
	f.model.Set(view)
	a.focusExplorerList()
}

func (a *app) focusExplorerList() {
	if a.focusFiles && a.files.List != nil && a.files.List.Valid() && a.filesView == a.files.List.Element {
		a.focusFiles = false
		if !a.quick.open && a.prompt == nil && a.confirm == nil {
			a.filesView.Focus()
		}
	}
}

// fileTree shows the workspace's virtualized Explorer and keeps its scroll
// state when switching between the regular tree and the filter projection.
func (a *app) fileTree(f *explorerFiles) {
	p := a.pal
	list := ui.Tree(func() []string { return f.model.Get().roots }, func(path string) string { return path }, func(path string) []string {
		if !a.explorerIsDir(path) {
			return nil
		}
		if v := f.model.Get(); v.children != nil {
			if kids := v.children(path); kids != nil {
				return kids
			}
		}
		return []string{}
	}, func(path string, r ui.TreeRow) {
		a.fileTreeRow(f, path, r)
	}).Expanded(f.Open).Select(f.choice).Indent(treeStep).RowHeight(explorerRowH).
		RowLabel(func(path string) string { return filepath.Base(path) }).Label(locales.SidebarExplorer()).
		Style(style.Grow(1), style.Padding(0, 6, 8, 6), style.Gap(0))
	list.SelectionColor(p.active).SelectionTextColor(p.text)
	f.List = list
	out := list.Element.Key("files").TrackScroll(f.scroll).Ref(&a.filesView)
	a.takeKeys(out, placeExplorer, func(ev ui.InputEvent) bool {
		return a.quickLookSpace(ev) || a.explorerInput(ev)
	})
	ui.Show(out.FocusWithin, func() {
		ui.Shortcut(ui.Cmd, ui.KeyC, func() { a.explorerInput(ui.InputEvent{Kind: ui.InputCommand, Text: "copy"}) })
		ui.Shortcut(ui.Cmd, ui.KeyV, func() { a.explorerInput(ui.InputEvent{Kind: ui.InputCommand, Text: "paste"}) })
	})
	out.OnKey(a.explorerTreeKey)
	ui.Watch(f.choice.Get, func(path, _ string) {
		if f != a.files || f.pressing || path == a.explorerChoice() {
			return
		}
		a.selectExplorerRow(a.explorerRowOf(path), 0)
		if path != "" && !a.explorerIsDir(path) {
			a.previewFile(path)
		}
		a.changed()
	})
	ui.Watch(f.reveal.Get, func(path, _ string) {
		if i := a.explorerRowOf(path); i >= 0 {
			list.ScrollTo(i, 0)
			f.reveal.Set("")
		}
	})
	ui.Watch(func() bool {
		a.uiChanges()
		return a.focusFiles
	}, func(_, _ bool) { a.focusExplorerList() })
	out.DrawOver(func(pt *ui.Painter, r ui.Rect) {
		if f.scroll.Y() > 0.5 {
			pt.FillGradient(ui.Rect{X: r.X, Y: r.Y, W: r.W, H: 6}, ui.LinearGradient{
				From: p.shadow, To: p.shadow.Alpha(0), Angle: 180,
			}, 0)
		}
	})
	ui.Watch(f.scroll.Y, func(_, _ float32) { out.Repaint() })
	over := a.explorerDropTarget(out, func() string { return a.root })
	ui.Watch(over.Get, func(on, _ bool) {
		a.rootMoveOver = on
		a.changed()
	})
	var cursorY float32
	out.OnPointerMove(func(_, y float32) { cursorY = y })
	below := func(y float32) bool {
		return y+f.scroll.Y() >= float32(f.Rows())*explorerRowH
	}
	out.OnPointer(func(ev ui.PointerEvent) {
		if ev.Kind == ui.PointerRelease && ev.Button == 0 && below(ev.Y) {
			a.clearExplorerChoice()
		}
	})
	out.ContextMenu(func(m *ui.Menu) {
		if below(cursorY) {
			a.clearExplorerChoice()
			a.explorerRootMenu(m)
		}
	})
	a.focusExplorerList()
}

func (a *app) clearExplorerChoice() {
	a.fileRow = -1
	a.clearExplorerSelection()
	a.files.choice.Set("")
	a.changed()
}

func (a *app) explorerTreeKey(k ui.KeyEvent) bool {
	path := a.explorerChoice()
	switch {
	case k.Mods == 0 && k.Key == ui.KeyEscape:
		if a.closeQuickLook() {
			return true
		}
		if a.filter.previous != nil {
			a.filter.query = ""
			a.focusFiles = true
			a.changed()
		} else {
			a.clearExplorerChoice()
		}
	case k.Mods == 0 && (k.Key == ui.KeyF2 || enterRenames && k.Key == ui.KeyEnter):
		if path != "" && !a.explorerMulti(path) {
			a.renameInTree(path)
			a.changed()
		}
	case k.Mods == 0 && k.Key == ui.KeyEnter || enterRenames && k.Mods == ui.Cmd && k.Key == ui.KeyDown:
		if path != "" && !a.explorerIsDir(path) {
			a.openFile(path, true)
		}
	case k.Mods == ui.Shift && a.shiftExplorerChoice(k.Key):
	default:
		return false
	}
	return true
}

func (a *app) fileTreeRow(f *explorerFiles, path string, treeRow ui.TreeRow) {
	c := ui.Current()
	p := a.pal
	isDir := a.explorerIsDir(path)
	entry := func() explorerRow { return f.model.Get().rows[path] }
	rename := func() *treeRename {
		a.uiChanges()
		if r := a.treeRename; r != nil && r.path == path {
			return r
		}
		return nil
	}
	row := ui.Row().Style(style.Grow(1), style.Gap(6), style.Align(style.Center), style.Height(explorerRowH))
	row.Tooltip(func() string {
		if entry().first != path {
			return a.tree.Rel(path)
		}
		return ""
	})
	treeRow.Element().Style(style.Background(func() style.Color {
		a.uiChanges()
		if a.explorerSel.Has(path) {
			return p.active
		}
		return style.Transparent
	}))
	if depth := treeRow.Depth(); depth > 0 {
		row.Draw(func(pt *ui.Painter, r ui.Rect) {
			a.treeGuides(pt, r, path, depth, remote.Dir(a.activeFile()))
		})
		ui.Effect(func() {
			a.uiChanges()
			row.Repaint()
		})
		if k := a.treeOpening.shown(entry().parent, c.Now()); k < 1 {
			row.Style(style.Enter(style.Opacity(k)), ui.Animate(&ui.Transition{
				Animation: ui.Animation{Duration: motionShow, Ease: ui.EaseOut},
			}))
		}
	}
	into := path
	if !isDir {
		into = remote.Dir(path)
	}
	over := a.explorerDropTarget(row, func() string { return into })
	row.Style(style.Radius(4), style.Background(func() style.Color {
		if over.Get() {
			return p.accent.Alpha(0.16)
		}
		return style.Transparent
	}))
	target := treeRow.Element()
	target.OnPointer(func(ev ui.PointerEvent) {
		switch ev.Kind {
		case ui.PointerPress:
			f.pressing = ev.Button == 0
		case ui.PointerRelease, ui.PointerCancel:
			f.pressing = false
		}
	})
	sidebarRowClick(target, func(clicks int, mods ui.Modifiers) {
		if a.treeRename != nil && a.treeRename.path == path {
			return
		}
		mods &= ui.Shift | ui.Cmd
		a.selectExplorerRow(a.explorerRowOf(path), mods)
		f.choice.Set(a.explorerChoice())
		a.filesView.Focus()
		switch {
		case mods != 0:
		case isDir && clicks < 2:
			f.Open.Toggle(path)
		case !isDir && clicks >= 2:
			a.openFile(path, true)
		case !isDir:
			a.previewFile(path)
		}
		a.changed()
	})
	src := &treeDrag{path: path, from: a}
	var value any = src
	if !isDir {
		value = dragItem{file: &fileDrag{path: path}, tree: src}
	}
	a.dragValue(target, value, func() []string { return []string{path} })
	target.OnDragging(func(in bool) {
		a.dragging = in
		if in && a.explorerSel.Len() > 0 {
			a.selectExplorerRow(a.explorerRowOf(path), 0)
			f.choice.Set(path)
		}
		a.changed()
	})
	row.ContextMenu(func(m *ui.Menu) {
		if a.treeRename == nil || a.treeRename.path != path {
			a.explorerRowMenu(m, path, isDir, into)
		}
	})
	row.Children(func() {
		type glyphStyle struct {
			icon  *ui.SVG
			color style.Color
		}
		ui.DynamicOn(func() glyphStyle {
			a.uiChanges()
			var icon *ui.SVG
			var color style.Color
			if isDir {
				icon, color = folderIcon(a.pal, path, f.Open.Has(path))
			} else {
				icon, color = fileIcon(a.pal, path)
			}
			return glyphStyle{icon, color}
		}, func(g glyphStyle) {
			iconElement(g.icon, 14, g.color).Style(style.Opacity(func() float32 {
				a.uiChanges()
				if a.isIgnored(path) {
					return 0.5
				}
				return 1
			}))
		})
		ui.DynamicOn(rename, func(r *treeRename) {
			if r != nil {
				name := f.model.Peek().rows[path].name
				lead := ""
				if base := filepath.Base(path); name != base && strings.HasSuffix(name, "/"+base) {
					lead = strings.TrimSuffix(name, base)
				}
				a.treeRenameField(r, lead)
				return
			}
			letter := func() byte {
				a.uiChanges()
				if isDir {
					return a.chainLetter(path, entry().first)
				}
				if e, ok := a.repositoryForPath(path).git.entries[path]; ok {
					return e.Letter()
				}
				return 0
			}
			ui.Text(func() string { return entry().name }).Style(style.FontSize(13), style.SingleLine(true), style.Shrink(1),
				style.TextColor(func() style.Color {
					git := letter()
					switch i := a.docIndex(path); {
					case i >= 0 && a.docs[i].dirty():
						return p.modifiedFg
					case a.isIgnored(path):
						return p.faint
					case git != 0:
						return gitColor(p, git)
					case path != a.activeFile() && !isDir:
						return mix(p.text, p.muted, 0.35)
					default:
						return p.text
					}
				}))
			ui.Show(func() bool { return a.chainLink(path, entry().first) }, a.linkMark)
			ui.Show(func() bool { return letter() != 0 }, func() {
				ui.Spacer()
				if isDir {
					ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Margin(0, 6, 0, 0), style.Background(func() style.Color {
						return gitColor(p, letter()).Alpha(0.8)
					}))
				} else {
					ui.Text(func() string { return string(letter()) }).Style(style.FontSize(11), style.FontWeight(600), style.Font(a.font.family), style.Padding(0, 4, 0, 0),
						style.TextColor(func() style.Color { return gitColor(p, letter()) }), style.NoShrink(true))
				}
			})
		})
	})
}

func (a *app) explorerRowMenu(m *ui.Menu, path string, isDir bool, dir string) {
	// The menu of a row chosen with others copies them all, and
	// renames or deletes none; of another row, it is that row's
	// alone, which the others stop being chosen with.
	multi := a.explorerMulti(path)
	if !multi {
		a.clearExplorerSelection()
	}
	paths := a.explorerPicked(path)
	a.pluginMenuItems(m, "explorer/context", path)
	m.Item(locales.NewFileEllipsis()).OnClick(func() { a.askNewEntry(dir, false) })
	m.Item(locales.NewFolderEllipsis()).OnClick(func() { a.askNewEntry(dir, true) })
	m.Separator()
	if a.conn == nil {
		m.Item(revealLabel()).OnClick(func() { a.host.reveal(path) })
	}
	if quickLookAvailable() && !isDir {
		m.Item(wave2bText().QuickLook).Disabled(multi).OnClick(func() { a.quickLookSelection(path) })
	}
	if !isDir {
		m.Item(locales.OpenInTerminal()).OnClick(func() { a.openTerminal(dir) })
	}
	if isDir {
		m.Item(locales.OpenInTerminal()).OnClick(func() { a.openTerminal(path) })
	}
	if isDir {
		m.Item(locales.FindInFolderEllipsis()).OnClick(func() { a.searchInFolder(a.tree.Rel(path)) })
	}
	m.Separator()
	if _, changed := a.repositoryForPath(path).git.entries[path]; changed && !isDir {
		m.Item(locales.CmdGitOpenChanges()).OnClick(func() { a.repositoryForPath(path).showChanges(diffTarget{path: path, any: true}, true) })
		m.Separator()
	}
	if !isDir && a.compareItems(m, path, paths) {
		m.Separator()
	}
	if !isDir {
		m.Item(locales.CmdFileOpenAsHex()).OnClick(func() { a.openAsHex(path) })
	}
	m.Item(locales.CopyLabel()).OnClick(func() { a.copyFiles(paths...) })
	m.Item(locales.ExplorerDuplicate()).Disabled(multi).OnClick(func() { a.copyPathsInto([]string{path}, remote.Dir(path)) })
	m.Item(locales.PasteLabel()).Disabled(len(a.clipboardSources()) == 0).OnClick(func() { a.pasteFiles(dir) })
	m.Separator()
	if a.conn != nil {
		m.Item(locales.UploadEllipsis()).OnClick(func() { a.askUpload(dir) })
		m.Item(locales.DownloadEllipsis()).OnClick(func() { a.askDownload(path) })
		m.Separator()
	}
	m.Item(locales.CopyPath()).OnClick(func() { a.services.WriteClipboard(joinPaths(paths, hostPath)) })
	m.Item(locales.CopyRelativePath()).OnClick(func() { a.services.WriteClipboard(joinPaths(paths, a.tree.Rel)) })
	// A file's, a folder's or the rows chosen together's history,
	// of one repository, and a file's links to its remote.
	if ctx := a.repositoryForPath(path); ctx.git.repo != nil {
		m.Separator()
		sameRepo := true
		for _, p := range paths {
			if a.repositoryForPath(p).git != ctx.git {
				sameRepo = false
				break
			}
		}
		switch {
		case multi:
			item := m.Item(locales.CmdGitPathsHistory())
			if !sameRepo {
				item.Disabled(true)
			}
			item.OnClick(func() {
				if sameRepo {
					a.showPathsHistory(paths)
				}
			})
		case isDir:
			m.Item(locales.CmdGitFolderHistory()).OnClick(func() { a.showFolderHistory(path) })
		default:
			m.Item(locales.CmdGitFileHistory()).OnClick(func() { a.showFileHistory(path) })
		}
		if !isDir {
			m.Item(locales.CmdGitOpenFileOnRemote()).OnClick(func() { a.fileOnRemote(path, nil, false) })
			m.Item(locales.CmdGitCopyPermalink()).OnClick(func() { a.fileOnRemote(path, nil, true) })
		}
	}
	m.Separator()
	m.Item(locales.RenameEllipsis()).Disabled(multi).OnClick(func() { a.renameInTree(path) })
	m.Item(a.trashLabel()).Disabled(multi).OnClick(func() { a.trash(path) })
}

func (a *app) explorerRootMenu(m *ui.Menu) {
	m.Item(locales.NewFileEllipsis()).OnClick(func() { a.askNewEntry(a.root, false) })
	m.Item(locales.NewFolderEllipsis()).OnClick(func() { a.askNewEntry(a.root, true) })
	m.Separator()
	if a.conn == nil {
		m.Item(revealLabel()).OnClick(func() { a.host.reveal(a.root) })
	}
	m.Item(locales.OpenInTerminal()).OnClick(func() { a.openTerminal(a.root) })
	m.Separator()
	m.Item(locales.PasteLabel()).Disabled(len(a.clipboardSources()) == 0).OnClick(func() { a.pasteFiles(a.root) })
	if a.conn != nil {
		m.Item(locales.UploadEllipsis()).OnClick(func() { a.askUpload(a.root) })
	}
}

// treeOpening follows the folders of the tree as they open, so that
// their rows come in rather than pop: the folders open in the last frame,
// and when each of those that opened since did.
type treeOpening struct {
	open   map[string]bool
	opened map[string]time.Time
}

// note takes the folders open at now: one that was not opens. The first
// frame takes them alone, as the tree shows as it was left.
func (o *treeOpening) note(open *ui.Set[string], now time.Time) {
	first := o.open == nil
	if first {
		o.open, o.opened = map[string]bool{}, map[string]time.Time{}
	}
	for dir, at := range o.opened {
		if now.Sub(at) >= motionShow {
			delete(o.opened, dir)
		}
	}
	if !first && open.Len() == len(o.open) {
		same := true
		for _, dir := range open.PeekKeys() {
			if !o.open[dir] {
				same = false
				break
			}
		}
		if same {
			return
		}
	}
	for _, dir := range open.PeekKeys() {
		if !first && !o.open[dir] {
			o.opened[dir] = now
		}
	}
	clear(o.open)
	for _, dir := range open.PeekKeys() {
		o.open[dir] = true
	}
}

// shown returns how far in the rows of folder dir are at now, from 0,
// as it opens, to 1.
func (o *treeOpening) shown(dir string, now time.Time) float32 {
	at, ok := o.opened[dir]
	if !ok {
		return 1
	}
	return ui.EaseOut(min(float32(now.Sub(at))/float32(motionShow), 1))
}

// treeGuides paints the indent guides of a row of the tree, depth deep,
// whose content is in r: a line down from the arrow of each folder above
// it, as VS Code draws them, brighter for the folder of the document shown.
func (a *app) treeGuides(pt *ui.Painter, r ui.Rect, path string, depth int, activeDir string) {
	p, th := a.pal, pt.Theme()
	x0 := treeGuideX(r.X, depth, th.Space(4), th.Space(1))
	gap := th.Space(1)
	y, h := r.Y-gap, r.H+2*gap
	dir := a.explorer.rows[path].parent
	for k := depth - 1; k >= 0; k-- {
		x := x0[k]
		col := p.guide
		if dir == a.explorer.members[activeDir] {
			col = p.guideNow
		}
		pt.Fill(ui.Rect{X: x, Y: y, W: 1, H: h}, col, 0)
		dir = a.explorer.rows[dir].parent
	}
}

// treeGuideX returns where the guides of a row depth deep, whose content
// starts at x, go: the middle of the arrow of the folder k levels down, for
// each k under depth. Before the content are the arrow and a gap, and on
// deeper rows their indentation and a gap more.
func treeGuideX(x float32, depth int, arrow, gap float32) []float32 {
	start := x - arrow - gap
	if depth > 0 {
		start -= float32(depth)*treeStep + gap
	}
	xs := make([]float32, depth)
	for k := range xs {
		xs[k] = start + arrow/2
		if k > 0 {
			xs[k] += float32(k)*treeStep + gap
		}
	}
	return xs
}

// targetDir is where new files go: the folder chosen in the tree, or the
// chosen file's, or the workspace's.
func (a *app) targetDir() string {
	if a.fileRow >= 0 && a.fileRow < a.files.Rows() {
		p := a.files.Item(a.fileRow)
		if a.explorerIsDir(p) {
			return p
		}
		return remote.Dir(p)
	}
	return a.root
}

// revealInTree opens the folders above a file, and chooses it and scrolls
// to it once the tree lists it.
func (a *app) revealInTree(path string) {
	if a.tree == nil || !remote.Contains(a.root, path) || remote.Clean(path) == remote.Clean(a.root) {
		return
	}
	if f := &a.filter; f.previous != nil {
		// The projection already opens each matched path's ancestors.
		// Revealing a preview must not fetch unrelated directories.
		if _, shows := f.projection.entries[path]; shows {
			a.selectInTree = path
		}
		return
	}
	a.selectInTree = path
	for d := remote.Dir(path); d != a.root && len(d) > len(a.root); {
		a.files.Open.Add(d)
		a.tree.Load(d)
		next := remote.Dir(d)
		if next == d {
			break
		}
		d = next
	}
}

func (a *app) canRevealExplorerPath(path string) bool {
	return path != "" && a.tree != nil && remote.Contains(a.root, path) && remote.Clean(path) != remote.Clean(a.root)
}

func (a *app) revealActiveInExplorer() { a.revealExplorerPath(a.activeFile()) }

func (a *app) revealExplorerPath(path string) {
	if !a.canRevealExplorerPath(path) {
		return
	}
	if a.filter.previous != nil {
		if _, shown := a.filter.projection.entries[path]; !shown {
			a.filter.query = ""
			a.syncExplorerFilter()
		}
	}
	a.showExplorer()
	a.revealInTree(path)
}

func (a *app) collapseExplorer() {
	if a.tree == nil {
		return
	}
	a.filter.query = ""
	a.syncExplorerFilter()
	a.files.Open.Clear()
	a.selectInTree = ""
	a.treeSynced = a.activeFile()
	a.rememberTabs()
}

func (a *app) askNewEntry(dir string, folder bool) {
	title := locales.NewFileTitle()
	if folder {
		title = locales.NewFolderTitle()
	}
	a.prompt = &prompt{title: title, hint: locales.InDir(a.relOrPath(dir)), done: func(name string) string {
		name = strings.TrimSpace(name)
		if name == "" {
			return locales.EnterName()
		}
		path := remote.Join(dir, name)
		if remote.Is(path) {
			a.newRemoteEntry(dir, path, folder)
			return ""
		}
		if _, err := os.Lstat(path); err == nil {
			return locales.NameExists()
		}
		if folder {
			if err := os.MkdirAll(path, 0o755); err != nil {
				return err.Error()
			}
		} else {
			if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
				return err.Error()
			}
			if err := os.WriteFile(path, nil, 0o644); err != nil {
				return err.Error()
			}
		}
		a.files.Open.Add(dir)
		a.tree.Refresh()
		a.indexRead.Invalidate()
		if !folder {
			// A file made anew opens as its source, to edit.
			a.openText(func() { a.openFile(path, true) })
		}
		return ""
	}}
}

// hasSlash reports whether a name has a separator of folders in it: a
// slash, which is one on every system, or Windows' backslash there.
func hasSlash(name string) bool {
	return strings.ContainsAny(name, "/"+string(filepath.Separator))
}

// askRename asks for a new name for path in a dialog, where the explorer
// cannot show it to edit in place.
func (a *app) askRename(path string) {
	a.prompt = &prompt{title: locales.RenameTitle(), hint: a.relOrPath(path), value: filepath.Base(path), done: func(name string) string {
		return a.renameEntry(path, name, false)
	}}
}

// renamed has the open documents follow the files renamed.
func (a *app) renamed(path, to string) {
	movedPath := func(file string) (string, bool) {
		sep := string(filepath.Separator)
		if remote.Is(path) || remote.Is(file) {
			sep = "/"
		}
		if file == path || strings.HasPrefix(file, path+sep) {
			return to + file[len(path):], true
		}
		return "", false
	}
	for _, d := range a.docs {
		if moved, ok := movedPath(d.path); ok {
			if a.tree != nil {
				a.tree.Unwatch(d.path)
			}
			d.path = moved
			if d.paged != nil {
				d.paged.Relocate(d.path)
			}
			d.diskGone = false
			if a.tree != nil {
				a.tree.Watch(d.path)
			}
		}
	}
	for _, v := range a.imageViewers() {
		if moved, ok := movedPath(v.path); ok {
			if a.tree != nil {
				a.tree.Unwatch(v.path)
				a.tree.Watch(moved)
			}
			a.loadImage(v)
			v.path, v.diskGone = moved, false
			if v.pdf != nil {
				v.pdf.path = moved
			}
		}
	}
	a.explorerSelectionMoved(path, to)
	if a.tree != nil {
		a.tree.Refresh()
	}
	a.indexRead.Invalidate()
	a.indexed = time.Time{}
	a.rememberTabs()
}

// newRemoteEntry makes a file or a folder on a remote folder's host, in
// the background, and opens the file.
func (a *app) newRemoteEntry(dir, path string, folder bool) {
	go func() {
		var err error
		if folder {
			if _, serr := vfs.Lstat(path); serr == nil {
				err = errors.New(locales.ErrNameExists())
			} else {
				err = vfs.MkdirAll(path)
			}
		} else {
			err = vfs.Create(path)
		}
		a.post(func() {
			if err != nil {
				a.fail("%s", locales.FailMake(filepath.Base(path), err.Error()))
				return
			}
			a.files.Open.Add(dir)
			a.tree.Refresh()
			a.indexRead.Invalidate()
			a.indexed = time.Time{}
			if !folder {
				// A file made anew opens as its source, to edit.
				a.openText(func() { a.openFile(path, true) })
			}
		})
	}()
}

// trashLabel is what moving a file to the trash is called, or deleting a
// remote one, which has no trash.
func (a *app) trashLabel() string {
	if a.conn != nil {
		return locales.DeletePermanently()
	}
	return trashLabel()
}

func (a *app) trash(path string) {
	if remote.Is(path) {
		a.present(&confirm{title: locales.DeleteQuestion(filepath.Base(path)),
			message: locales.DeleteRemoteDetail(remote.HostOf(path)),
			ok:      locales.ButtonDelete(), danger: true, run: func() {
				go func() {
					err := vfs.RemoveAll(path)
					a.post(func() {
						if err != nil {
							a.fail("%s", locales.FailDelete(filepath.Base(path), err.Error()))
							return
						}
						a.tree.Refresh()
						a.indexRead.Invalidate()
						a.indexed = time.Time{}
					})
				}()
			}})
		return
	}
	if err := a.host.trash(path); err != nil {
		a.fail("%s", locales.FailMoveTo(filepath.Base(path), trashName(), err.Error()))
		return
	}
	a.tree.Refresh()
	a.indexRead.Invalidate()
}

func (a *app) relOrPath(path string) string {
	if a.root != "" {
		if path == a.root {
			return filepath.Base(a.root)
		}
		if rel, err := remote.Rel(a.root, path); err == nil && rel != ".." && !strings.HasPrefix(rel, "../") && !remote.IsAbs(rel) {
			return rel
		}
	}
	return shortenHome(path)
}

// gitColor is the color of a file of a letter of Git's: changed, added,
// removed or in conflict, as text.
func gitColor(p *palette, letter byte) style.Color {
	switch letter {
	case 'A', 'U':
		return p.addedFg
	case 'D':
		return p.removedFg
	case 'C':
		return p.dangerFg
	}
	return p.modifiedFg
}

// mix blends from toward to by t.
func mix(from, to style.Color, t float32) style.Color { return from.Mix(to, t) }
