package main

import (
	"cmp"
	"slices"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/locales"
)

// crossFade is how a tab's cross comes and goes with the pointer.
var crossFade = style.Of(ui.Animate(&ui.Transition{Animation: motionAnimation(motionTap)}), style.Enter(style.Opacity(0)), style.Exit(style.Opacity(0)))

// tabWheelGlide is how a notch of the wheel scrolls the tabs, as it scrolls
// a container elsewhere; tabWheelLand is a touchpad's move, which already
// follows the fingers, and so lands in the frame after it.
var (
	tabWheelGlide = ui.Animation{Duration: motionShow, Ease: ui.EaseOut}
	tabWheelLand  = ui.Animation{Duration: time.Millisecond, Ease: ui.EaseOut}
)

// tabStrip mounts a stable row for each open tab and moves those rows as
// tabs are reordered. Style and label bindings follow the tab's state.
func (a *app) tabStrip(col *column) {
	ui.Row().Style(style.Height(tabStripH), style.Align(style.Center),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.strip })).
		ContextMenu(func(m *ui.Menu) {
			a.columnLockMenu(m, col)
			a.paneMenu(m, col, col.tab())
		}).Children(func() {
		ui.Box().Style(style.Position(style.Absolute), style.Left(0), style.Right(0), style.Bottom(0),
			style.Height(1), style.Background(style.Palette.Border))
		strip := ui.ScrollView().Key("tabs").TrackScroll(col.tabScroll).
			Style(style.Direction(style.Horizontal), style.Overflow(style.ScrollX), style.Grow(1), style.Height(tabStripH)).
			OnScroll(func(ev ui.ScrollEvent) bool { return a.tabWheel(col, ev) })
		strip.OnPointer(func(ev ui.PointerEvent) {
			if ev.Kind == ui.PointerPress && ev.Clicks == 2 && ev.Button == 0 {
				atTab := slices.ContainsFunc(col.tabs, func(t *colTab) bool { return t.element.Bounds().Contains(ev.Window) })
				if !atTab {
					a.newFileIn(col)
					a.changed()
				}
			}
		})
		over := a.tabDrop(strip, col, nil)
		strip.Children(func() {
			ui.Row().Style(style.Height(tabStripH), style.Align(style.Stretch)).Children(func() {
				ui.For(func() []*colTab { a.uiChanges(); return col.tabs }, func(t *colTab) int { return t.id }, func(t *colTab) {
					a.tabButton(col, t)
				})
				ui.Box().Style(style.Width(2), style.Background(style.Palette.Accent)).Hidden(func() bool { return !over.Get() })
			})
		})
		ui.Row().Style(style.Padding(0, 6, 0, 4)).Children(func() {
			ui.Show(func() bool { a.uiChanges(); return col.locked }, func() {
				a.iconButton(iconLock(), locales.UnlockColumn(), true).OnClick(func() {
					a.post(func() { a.toggleColumnLock(col) })
				})
			})
			a.zoomPaneButton(col)
			ui.Show(func() bool { a.uiChanges(); return col.locked || len(col.tabs) > 0 }, func() {
				a.iconButton(iconColumns(), a.withKey(locales.CmdViewSplitRight(), "view.splitRight"), false).
					ContextMenu(func(m *ui.Menu) { a.paneMenu(m, col, col.tab()) }).
					OnClick(func() { a.runInPane(col, col.tab(), a.splitRight) })
			})
		})
	})
}

// tabDrop routes internal tabs and native files to the same insertion point.
func (a *app) tabDrop(el ui.Element, col *column, before *colTab) *ui.Signal[bool] {
	over := ui.NewSignal(false)
	index := func() int {
		if _, i := a.locate(before); i >= 0 {
			return i
		}
		return len(col.tabs)
	}
	el.OnDragOver(func(it dragItem, entered bool) { over.Set(entered && (a.owns(it) || a.carrier(it) != nil)) }).
		OnDrop(func(it dragItem, _ ui.Point) {
			a.dropInColumn(it, col, index())
			a.changed()
		}).OnFileDragOver(over.Set).
		OnFileDrop(func(paths []string) { a.post(func() { a.dropFiles(paths, col, index()) }) })
	return over
}

func (a *app) tabButton(col *column, t *colTab) {
	active := func() bool { a.uiChanges(); return col.tab() == t }
	name := func() string { a.uiChanges(); return t.name() }
	tip := func() string {
		a.uiChanges()
		switch {
		case t.tool != nil, t.issue != nil:
			return t.name()
		case t.term == nil:
			return a.relOrPath(t.path())
		default:
			return locales.TabTerminal()
		}
	}
	tab := ui.ButtonBase().Key(t.id).Ref(&t.element).Style(
		style.Padding(0, 6, 0, 12), style.Gap(7), style.Align(style.Center),
		style.BorderColor(style.Palette.Border), style.BorderWidth(0, 1, 0, 0), tabMotion,
		style.Background(func() style.Color {
			if active() {
				return a.pal.editor
			}
			return a.pal.strip
		}), style.Hover(style.Background(style.Palette.SurfaceHover))).
		Label(name).Tooltip(tip).Drag(dragItem{tab: t}).
		OnDragging(func(dragging bool) { a.dragging = dragging; a.changed() }).
		ContextMenu(func(m *ui.Menu) { a.tabMenu(m, col, t) })
	hover := ui.NewSignal(false)
	tab.OnHover(hover.Set)
	activate := func() {
		if i := slices.Index(col.tabs, t); i >= 0 {
			a.activate(col, i, true)
			a.changed()
		}
	}
	tab.OnClick(activate).OnPointer(func(ev ui.PointerEvent) {
		if a.tabMiddle(t, ev, tab.LayoutBounds()) {
			return
		}
		if ev.Kind == ui.PointerPress && ev.Button == 0 {
			if ev.Clicks == 2 {
				a.keepTab(t)
			}
			activate()
		}
	})
	over := a.tabDrop(tab, col, t)
	ui.Watch(active, func(on, _ bool) {
		if on {
			tab.ScrollIntoView(ui.ScrollIntoViewOptions{})
		}
	})
	tab.Children(func() {
		ui.Box().Style(style.Position(style.Absolute), style.Left(0), style.Right(0), style.Bottom(0),
			style.Height(1), style.Background(style.Palette.Border)).Hidden(active)
		ui.Box().Style(style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0),
			style.Width(2), style.Background(style.Palette.Accent)).Hidden(func() bool { return !over.Get() })
		ui.Box().Key("line").Style(style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0),
			style.Height(2), style.Background(func() style.Color {
				a.uiChanges()
				if a.hadKeys() == col {
					return a.pal.accent
				}
				return a.pal.faint
			})).Hidden(func() bool { return !active() }).Draw(func(p *ui.Painter, r ui.Rect) {
			if a.hadKeys() == col && a.pal.gilt.A != 0 {
				drawGilt(p, r, a.pal)
			}
		})
		type tabGlyph struct {
			icon *ui.SVG
			tint style.Color
			bg   style.Color
		}
		ui.DynamicOn(func() tabGlyph {
			a.uiChanges()
			p := a.pal
			icon, tint, bg := iconTerminal(), p.muted, p.strip
			if active() {
				bg = p.editor
			}
			switch {
			case t.diff != nil && t.diff.commit != nil && t.diff.commit.pr != nil:
				icon, tint = iconPullRequest(), p.accent
			case t.diff != nil && t.diff.commit != nil:
				icon, tint = iconCommit(), p.accent
			case t.diff != nil:
				icon, tint = iconDiff(), p.changed
			case t.tool != nil:
				icon, tint = t.tool.icon(), p.accent
			case t.issue != nil:
				icon, tint = t.issue.icon(), p.addedFg
			case t.term == nil:
				icon, tint = fileIcon(p, cmp.Or(t.path(), t.name()))
			}
			return tabGlyph{icon, tint, bg}
		}, func(g tabGlyph) {
			if t.term != nil {
				a.termIcon(t.term, 14, g.tint, g.bg)
			} else {
				iconElement(g.icon, 14, g.tint)
			}
		})
		gone := func() bool { a.uiChanges(); return t.ed != nil && t.ed.diskGone || t.view != nil && t.view.diskGone }
		ui.Text(name).Style(style.FontSize(12.5), style.SingleLine(true), style.MaxWidth(220),
			style.Italic(func() bool { a.uiChanges(); return t.transient }),
			style.Strikethrough(gone), style.TextColor(func() style.Color {
				switch {
				case gone():
					return a.pal.dangerFg
				case active():
					return a.pal.text
				default:
					return a.pal.muted
				}
			}))
		overX := ui.NewSignal(false)
		x := ui.ButtonBase().Style(style.Width(18), style.Height(18), style.Radius(4), style.Justify(style.Center), style.Align(style.Center),
			hoverFade, style.Hover(style.Background(style.Palette.SurfaceHover))).
			Label(func() string { a.uiChanges(); return t.closeLabel() }).OnHover(overX.Set).
			OnClick(func() { a.post(func() { a.closeTab(t, nil, nil) }) })
		x.Children(func() {
			ui.Show(func() bool { a.uiChanges(); return !overX.Get() && t.ed != nil && t.ed.dirty() }, func() {
				ui.Box().Key("dot").Style(style.Width(8), style.Height(8), style.Radius(4),
					style.Background(style.Palette.Text.Alpha(0.7)))
			}, func() {
				ui.Show(func() bool { a.uiChanges(); return !overX.Get() && t.pinned }, func() {
					ui.Icon(iconPin()).Key("pin").Style(style.FontSize(12), style.TextColor(style.Palette.TextMuted), crossFade)
				}, func() {
					ui.Icon(iconX()).Key("x").Style(style.FontSize(13), style.TextColor(style.Palette.TextMuted)).
						Hidden(func() bool { return !active() && !hover.Get() && !overX.Get() })
				})
			})
		})
	})
}

// middleButton is the middle mouse button, as InputEvent.Button names it:
// 0 the primary button and 1 the secondary.
const middleButton = 2

// tabMiddle takes the input of the middle button on a tab, which closes
// the tab rather than shows it, as a browser's tabs do. The press is
// taken, so that the release comes back here wherever in the tab it is,
// and the tab it is on is remembered while it is held, so that the frames
// between do not show it. Let go of off the tab, box as the last frame
// laid it out, it closes nothing, as in a browser.
func (a *app) tabMiddle(t *colTab, ev ui.PointerEvent, box ui.Rect) bool {
	if ev.Button != middleButton {
		// A press of another button ends one of the middle whose release
		// never came, which would keep the tab from showing.
		if ev.Kind == ui.PointerPress {
			a.middle = nil
		}
		return false
	}
	switch ev.Kind {
	case ui.PointerPress:
		a.middle = t
		return true
	case ui.PointerCancel:
		a.middle = nil
		return true
	case ui.PointerRelease:
		on := box.W == 0 || ev.X >= 0 && ev.Y >= 0 && ev.X < box.W && ev.Y < box.H
		if a.middle == t && on {
			a.post(func() { a.closeTab(t, nil, nil) })
		}
		a.middle = nil
		return true
	}
	return false
}

// tabWheel scrolls a column's tabs with the wheel: a plain wheel, which a
// container that only scrolls sideways leaves alone, scrolls them as
// browsers scroll their tabs. A sideways wheel, or one with Shift, which
// turns it sideways, is the container's own.
func (a *app) tabWheel(col *column, ev ui.ScrollEvent) bool {
	// swipeSideways the other way around: the wheel goes down as the tabs go
	// sideways, and a touchpad's swipe carries a little of the other way.
	if ev.Mods&ui.Shift != 0 || max(ev.DY, -ev.DY) <= max(ev.DX, -ev.DX) {
		return false
	}
	// A notch glides there, as it scrolls the containers the wheel is left;
	// a touchpad's moves follow the fingers, and land at once. Notches on
	// their way pile up from where the last aimed, since the glide does not
	// tell where it goes.
	s := col.tabScroll
	if !s.Scrolling() {
		col.tabWheelTo = s.X()
	}
	col.tabWheelTo = clamp(col.tabWheelTo+ev.DY, 0, s.MaxX())
	slide := tabWheelGlide
	if ev.Precise {
		slide = tabWheelLand
	}
	s.ScrollTo(col.tabWheelTo, s.Y(), slide)
	return true
}

// tabMenu is the menu of a tab.
func (a *app) tabMenu(m *ui.Menu, col *column, t *colTab) {
	// show makes the tab the one commands are for.
	show := func(fn func()) { a.runInPane(col, t, fn) }
	m.Item(locales.TabClose()).OnClick(func() {
		a.post(func() { a.closeTab(t, nil, nil) })
	})
	m.Item(locales.TabCloseOthers()).Disabled(len(col.tabs) < 2).OnClick(func() {
		a.post(func() { a.closeOthers(col, t) })
	})
	_, i := a.locate(t)
	m.Item(locales.TabCloseRight()).Disabled(i < 0 || i+1 >= len(col.tabs)).OnClick(func() {
		a.post(func() { a.closeTabsToRight(t) })
	})
	m.Item(locales.TabCloseSaved()).Disabled(!slices.ContainsFunc(col.tabs, savedTab)).OnClick(func() {
		a.post(func() { a.closeSavedTabs(col) })
	})
	m.Item(locales.TabCloseAll()).OnClick(func() {
		// Pinned tabs stay.
		a.post(func() {
			a.closeTabs(slices.DeleteFunc(slices.Clone(col.tabs), func(t *colTab) bool { return t.pinned }), nil, nil)
		})
	})
	pin := locales.TabPin()
	if t.pinned {
		pin = locales.TabUnpin()
	}
	m.Item(pin).OnClick(func() {
		a.post(func() { a.pinTab(t, !t.pinned) })
	})
	m.Separator()
	var pluginDoc *document
	if t.ed != nil {
		pluginDoc = t.ed.document
	}
	a.pluginMenuItems(m, "tab/context", t.path(), a.pluginContext("tab/context", pluginDoc))
	a.columnLockMenu(m, col)
	m.Item(locales.CmdViewSplitRight()).OnClick(func() {
		show(a.splitRight)
	})
	m.Item(locales.CmdViewSplitDown()).OnClick(func() {
		show(a.splitDown)
	})
	a.paneLayoutMenu(m, col, t)
	at := slices.Index(a.cols, col)
	alone := len(col.tabs) < 2
	m.Item(locales.MoveToNextColumn()).Disabled(alone && at == len(a.cols)-1).OnClick(func() {
		show(func() { a.moveTabBy(1) })
	})
	m.Item(locales.MoveToPrevColumn()).Disabled(alone && at == 0).OnClick(func() {
		show(func() { a.moveTabBy(-1) })
	})
	a.moveToProjectMenu(m, t)
	if t.term != nil {
		m.Item(locales.TermMoveLockedRight()).OnClick(func() {
			a.post(func() { a.terminalToLockedRight(t.term) })
		})
		m.Item(locales.MoveToPanel()).OnClick(func() {
			a.post(func() { a.terminalToPanel(t.term) })
		})
		m.Item(locales.TermRename()).OnClick(func() {
			a.post(func() { a.askRenameTerminal(t.term) })
		})
		a.hcMenu(m, t.term)
		return
	}
	m.Separator()
	if d := t.ed; d != nil && canPreview(d.document) {
		label := locales.ShowPreview()
		if d.preview != nil {
			label = locales.ShowSource()
		}
		m.Item(label).OnClick(func() {
			show(func() { a.setPreview(d, d.preview == nil); a.focusColumn() })
		})
		m.Item(locales.CmdViewPreviewToSide()).OnClick(func() {
			show(a.previewToSide)
		})
	}
	path := t.path()
	if t.diff != nil {
		m.Item(locales.OpenFile()).OnClick(func() {
			show(a.openChanges)
		})
	} else if t.ed != nil && path != "" && a.repositoryForPath(path).git.repo != nil {
		m.Item(locales.CmdGitOpenChanges()).OnClick(func() { show(a.openChanges) })
	}
	m.Item(locales.ScmRevealInExplorer()).Disabled(!a.canRevealExplorerPath(path)).OnClick(func() {
		a.post(func() { a.revealExplorerPath(path) })
	})
	m.Item(revealLabel()).Disabled(path == "" || remote.Is(path)).OnClick(func() {
		a.host.reveal(path)
	})
	m.Item(locales.CopyPath()).Disabled(path == "").OnClick(func() {
		a.copyPath(path, false)
	})
	m.Item(locales.CopyRelativePath()).Disabled(path == "").OnClick(func() {
		a.copyPath(path, true)
	})
	if path != "" && a.repositoryForPath(path).git.repo != nil {
		m.Separator()
		m.Item(locales.CmdGitFileHistory()).OnClick(func() {
			a.post(func() { a.showFileHistory(path) })
		})
		m.Item(locales.CmdGitOpenFileOnRemote()).OnClick(func() {
			a.post(func() { a.fileOnRemote(path, t.ed, false) })
		})
		m.Item(locales.CmdGitCopyPermalink()).OnClick(func() {
			a.post(func() { a.fileOnRemote(path, t.ed, true) })
		})
	}
}

func (a *app) runInPane(col *column, t *colTab, run func()) {
	a.post(func() {
		if t != nil {
			col, i := a.locate(t)
			if col == nil {
				return
			}
			a.activate(col, i, true)
		} else if slices.Contains(a.cols, col) {
			a.focusPane(col)
		} else {
			return
		}
		run()
	})
}

func (a *app) paneMenu(m *ui.Menu, col *column, t *colTab) {
	for _, split := range []struct {
		label string
		down  bool
	}{
		{locales.CmdViewSplitRight(), false}, {locales.CmdViewSplitDown(), true},
	} {
		m.Item(split.label).OnClick(func() {
			a.runInPane(col, t, func() {
				if t == nil {
					a.newEmptyColumn(split.down)
				} else {
					a.split(split.down)
				}
			})
		})
	}
	a.paneLayoutMenu(m, col, t)
}

func (a *app) paneLayoutMenu(m *ui.Menu, col *column, t *colTab) {
	m.Submenu(locales.MenuPaneLayout(), func(sub *ui.Menu) {
		command := func(label string, enabled bool, run func()) {
			sub.Item(label).Disabled(!enabled).OnClick(func() {
				a.runInPane(col, t, run)
			})
		}
		several := len(a.cols) > 1
		command(locales.CmdViewFocusLeft(), several, func() { a.focusPaneToward(false, false) })
		command(locales.CmdViewFocusRight(), several, func() { a.focusPaneToward(false, true) })
		command(locales.CmdViewFocusUp(), several, func() { a.focusPaneToward(true, false) })
		command(locales.CmdViewFocusDown(), several, func() { a.focusPaneToward(true, true) })
		command(locales.CmdViewNextColumn(), several, func() { a.focusColumnBy(1) })
		command(locales.CmdViewPrevColumn(), several, func() { a.focusColumnBy(-1) })
		sub.Separator()
		command(locales.CmdViewMoveTabSplitRight(), t != nil, func() { a.moveTabToSplit(false) })
		command(locales.CmdViewMoveTabSplitDown(), t != nil, func() { a.moveTabToSplit(true) })
		command(locales.CmdViewMoveTabNextPane(), several && t != nil, a.moveTabToNextPane)
		sub.Separator()
		command(locales.CmdViewSwapPanes(), several, a.swapPanes)
		command(locales.CmdViewRotatePanes(), several, a.rotatePanes)
		command(locales.CmdViewEqualizePanes(), several, a.equalizePanes)
		command(locales.CmdViewClosePane(), several || t != nil, a.closePane)
	})
}

func (a *app) columnLockMenu(m *ui.Menu, col *column) {
	label := locales.LockColumn()
	if col.locked {
		label = locales.UnlockColumn()
	}
	m.Item(label).OnClick(func() {
		a.post(func() { a.toggleColumnLock(col) })
	})
}
