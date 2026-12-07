package main

import (
	"cmp"
	_ "embed"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/git"
	kerneltext "lidelle/internal/kernel/text"
	"lidelle/internal/remote"
	"lidelle/locales"
)

const (
	titleBarH  = 38
	tabStripH  = 35
	crumbsH    = 24
	statusBarH = 24
	panelHeadH = 34
	// panelTitleW is the least width of a panel at a side that still
	// shows its title, past the room its terminals and tools need.
	panelTitleW = 300
)

// view mounts the workbench. Each pane owns its bindings and its overlays.
func (a *app) view() {
	c := ui.Current()
	c.SetCaretBlinkDuration(caretIdle)
	a.setServices(c)
	a.review.ctx = c
	if !a.font.is(a.settings.Prefs) {
		a.font = newCodeFont(a.settings.Prefs)
	}
	if !a.started && !a.loadsClosed {
		a.started = true
		a.start()
	}
	a.drain()
	if a.loadsClosed {
		return
	}
	a.refreshWorkbench(c)
	ui.Watch(a.uiChanges, func(_, _ uint64) { a.refreshWorkbench(c) })
	ui.Watch(func() bool { return c.Theme().Dark }, func(_, _ bool) { a.invalidate() })
	ui.Watch(func() bool {
		return c.WindowActive().Get() && !c.WindowHidden().Get() && !c.Preferences().ReduceMotion
	}, func(active, _ bool) {
		a.activity.suspended = !active
		if active {
			a.inputActivity(c.Now())
		}
		a.invalidate()
	})
	root := ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color {
			a.uiChanges()
			if a.showsSidebarVibrancy() {
				return style.Transparent
			}
			return a.pal.chrome
		})).
		ObserveInput(func(ui.InputEvent) {
			a.inputActivity(c.Now())
			a.invalidate()
		}).
		OnPointerMove(func(_, _ float32) { a.inputActivity(c.Now()) })
	root.Children(func() {
		a.titleBar()
		ui.Row().Style(style.Grow(1), style.MinHeight(0), style.Align(style.Stretch)).Children(func() {
			ui.Show(func() bool { a.uiChanges(); return a.rail != nil }, func() { a.rail() })
			ui.Show(func() bool { a.uiChanges(); return a.window.PanelOpen && a.panelSide() == "left" }, func() { a.sidePanel(false) })
			ui.Show(func() bool { a.uiChanges(); return !a.window.SidebarClosed && !a.settings.SidebarRight }, func() { a.sidebarPane(false) })
			main := ui.Column().Key("main").Style(style.MinWidth(0), style.Dynamic(func() style.Attr {
				a.uiChanges()
				if a.panelMax && a.window.PanelOpen && a.panelSide() != "bottom" {
					return style.Of(style.Grow(0), style.Width(0))
				}
				left := a.rail == nil && (!a.window.PanelOpen || a.panelSide() != "left") && (a.window.SidebarClosed || a.settings.SidebarRight)
				right := a.inspector == nil && (!a.window.PanelOpen || a.panelSide() != "right") && (a.window.SidebarClosed || !a.settings.SidebarRight)
				return style.Of(style.Grow(1), a.cardStyle(left, right))
			}))
			main.Children(a.main)
			ui.DynamicOn(func() *inspector { a.uiChanges(); return a.inspector }, func(i *inspector) {
				if i != nil {
					a.inspectorView(i)
				}
			})
			ui.Show(func() bool { a.uiChanges(); return !a.window.SidebarClosed && a.settings.SidebarRight }, func() { a.sidebarPane(true) })
			ui.Show(func() bool { a.uiChanges(); return a.window.PanelOpen && a.panelSide() == "right" }, func() { a.sidePanel(true) })
		})
		a.statusBar()
	})
	a.quickOpenView()
	a.branchPickerView()
	a.stashPickerView()
	a.prPickerView()
	a.prChecksView()
	a.worktreePickerView()
	a.repositoryPickerView()
	a.recentPickerView()
	a.tabSwitcherView()
	a.pluginPickerView()
	a.hoverView()
	a.signatureHelpView()
	a.themePickerView()
	a.remotePickerView()
	a.conflictsView()
	a.diagramOverlayView()
	a.drawWave2BOverlay()
	a.promptView()
	a.confirmView()
	a.signinView()
	a.shortcuts()
	a.windowKeys()
}

func (a *app) refreshWorkbench(c *ui.Context) {
	if a.loadsClosed {
		return
	}
	if p := a.settings.Prefs; !a.font.is(p) {
		a.font = newCodeFont(p)
	}
	for _, d := range a.docs {
		if d.pastedLanguage && d.buf.Snapshot().Len() == 0 {
			a.clearDocumentLanguage(d)
		}
	}
	a.pumpChain()
	a.pal = a.applyTheme()
	updateLinuxControlsTheme(a.fade.to)
	a.themeTerminals()
	a.fontTerminals()
	a.copyTerminals()
	a.noteFrame(c.Now())
	c.SetZoom(float32(math.Pow(1.2, float64(a.settings.ZoomLevel))))
	keys := -1
	for i, col := range a.cols {
		if (a.zoomed == nil || col == a.zoomed) && col.body.FocusWithin() {
			keys = i
		}
		if t := col.tab(); t != nil {
			if t.ed != nil && t.ed.area.Focused() {
				t.ed.typist = t.ed
			}
			if v := t.diff; v != nil && v.editing != nil && v.editing.ed.composing && !v.pane.FocusWithin() {
				v.editing.endCompose()
			}
		}
	}
	if keys >= 0 && keys != a.keysCol && a.column().holds != holdAsked {
		a.col = keys
		a.keyboardTo(a.cols[keys])
	}
	a.keysCol = keys
	a.findCol = a.column()
	if a.zoomed != nil && (a.findCol != a.zoomed || len(a.cols) < 2) {
		a.restoreZoomPane()
	}
	if a.crumbs.open && !a.crumbsValid() {
		a.closeCrumbs()
	}
	switch {
	case a.panelTerm != nil && (a.panelTerm.view.FocusWithin() || a.panelTerm.findInput.Focused()):
		a.focus = paneTerminal
	case a.filesView.FocusWithin():
		a.focus = paneFiles
	case a.findCol != nil && a.findCol.body.FocusWithin():
		a.focus = paneEditor
	}
	if a.held != nil && (a.blurred || a.keyFocus != placeEditor && a.keyFocus != placeInput && a.keyFocus != placeDiff) {
		a.held = nil
	}
	a.autoSaveTick()
	if s := &a.completion; s.ed != nil && (a.activeEditor() != s.ed || !s.ed.area.Focused() || a.blurred) {
		a.closeCompletion()
	}
	a.followRelatedFile()
	a.syncSidebarVibrancy()
	if q := quickFixes[a]; q != nil {
		a.followQuickFix(q)
	}
	inEditor := a.keyFocus == placeEditor
	d := a.activeEditor()
	copyAll := inEditor && d != nil && len(d.cursors) > 0
	if inEditor != a.cutInEditor || copyAll != a.copyAll {
		a.cutInEditor, a.copyAll = inEditor, copyAll
		a.host.menuChanged()
	}
	for _, msg := range a.errors {
		c.Toast(msg)
	}
	a.errors = a.errors[:0]
	if len(a.notes) > 0 {
		a.toldAt = c.Now()
	}
	for _, n := range a.notes {
		if n.action != nil {
			c.ToastAction(n.message, n.label, n.action)
		} else {
			c.Toast(n.message)
		}
	}
	clear(a.notes)
	a.notes = a.notes[:0]
	a.pluginTick()
	a.tick()
}

func (a *app) sidebarPane(right bool) {
	c := ui.Current()
	w := a.window
	at, dir := edgeRight, float32(1)
	border := style.BorderWidth(0, 1, 0, 0)
	if right {
		at, dir = edgeLeft, -1
		border = style.BorderWidth(0, 0, 0, 1)
	}
	box := ui.Column().Key("sidebar").Style(style.Width(func() style.Length {
		a.uiChanges()
		return style.Length(w.SidebarWidth)
	}), style.NoShrink(true), border, style.BorderColor(func() style.Color {
		a.uiChanges()
		return a.pal.seam()
	}))
	a.grained(box)
	box.Children(func() {
		a.sidebar()
		a.splitter(at, func(d float32) {
			width := c.Size().Peek().Width
			w.SidebarWidth = clamp(w.SidebarWidth+dir*d, 160, max(width-320, 160))
		})
	})
}

// main holds the editor and the terminal when the panel is below it.
func (a *app) main() {
	c := ui.Current()
	bottom := func() bool {
		a.uiChanges()
		return a.window.PanelOpen && a.panelSide() == "bottom"
	}
	ui.DynamicOn(func() link { a.uiChanges(); return a.link }, func(link) { a.remoteBanner() })
	ui.Column().Key("editor").Style(style.Grow(1), style.MinHeight(0), style.Background(func() style.Color {
		a.uiChanges()
		return a.pal.editor
	}), style.Overflow(style.Clip)).
		Hidden(func() bool { return bottom() && a.panelMax }).
		Children(a.columns)
	ui.Show(bottom, func() {
		room := func() float32 { return max(c.Size().Get().Height-titleBarH-statusBarH-80, 80) }
		box := ui.Column().Key("panel").Style(style.NoShrink(true), style.BorderWidth(1, 0, 0, 0),
			style.BorderColor(func() style.Color { a.uiChanges(); return a.pal.border }),
			style.Dynamic(func() style.Attr {
				a.uiChanges()
				if a.panelMax {
					return style.Grow(1)
				}
				return style.Height(clamp(a.window.PanelHeight, 80, room()))
			}))
		box.Children(func() {
			a.panel()
			ui.Show(func() bool { a.uiChanges(); return !a.panelMax }, func() {
				a.splitter(edgeTop, func(d float32) {
					a.window.PanelHeight = clamp(a.window.PanelHeight-d, 80, room())
				})
			})
		})
	})
}

// panelSide is the side the terminal panel is on: "bottom", "left" or
// "right".
func (a *app) panelSide() string {
	switch a.settings.PanelPosition {
	case "left", "right":
		return a.settings.PanelPosition
	}
	return "bottom"
}

// sidePanel mounts the terminal panel on the outside edge of the workbench.
func (a *app) sidePanel(right bool) {
	c := ui.Current()
	at, dir := edgeRight, float32(1)
	border := style.BorderWidth(0, 1, 0, 0)
	if right {
		at, dir = edgeLeft, -1
		border = style.BorderWidth(0, 0, 0, 1)
	}
	room := func() float32 {
		width := c.Size().Get().Width - 320
		if !a.window.SidebarClosed {
			width -= a.window.SidebarWidth
		}
		if a.rail != nil {
			width -= railW
		}
		return max(width, minPanelW)
	}
	box := ui.Column().Key("panel").Style(style.NoShrink(true), border,
		style.BorderColor(func() style.Color { a.uiChanges(); return a.pal.border }),
		style.Dynamic(func() style.Attr {
			a.uiChanges()
			if a.panelMax {
				return style.Grow(1)
			}
			return style.Width(clamp(a.window.PanelWidth, minPanelW, room()))
		}))
	box.Children(func() {
		a.panel()
		ui.Show(func() bool { a.uiChanges(); return !a.panelMax }, func() {
			a.splitter(at, func(d float32) {
				a.window.PanelWidth = clamp(a.window.PanelWidth+dir*d, minPanelW, room())
			})
		})
	})
}

// edge is an edge of a pane, which its splitter is along.
type edge int

const (
	edgeRight edge = iota // the sidebar's, on the left
	edgeTop               // the panel's
	edgeLeft              // a column's, after the first, or the sidebar's on the right
	edgeBottom
)

// splitter is the handle along an edge of a pane. drag gets the change
// in position along the axis that the handle resizes.
func (a *app) splitter(at edge, drag func(float32)) ui.Element {
	h := ui.Box().Style(style.Position(style.Absolute))
	switch at {
	case edgeTop:
		h.Style(style.Top(0), style.Left(0), style.Right(0), style.Height(5), style.Cursor(style.CursorResizeNS))
	case edgeLeft:
		h.Style(style.Top(0), style.Bottom(0), style.Left(0), style.Width(5), style.Cursor(style.CursorResizeEW))
	default:
		h.Style(style.Top(0), style.Bottom(0), style.Right(0), style.Width(5), style.Cursor(style.CursorResizeEW))
	}
	lit := ui.NewAnimated(float32(0), motionAnimation(motionShow))
	var last ui.Point
	var along float32
	var pressed bool
	h.OnHover(func(in bool) {
		if pressed {
			return
		}
		anim := motionAnimation(motionShow)
		if in {
			anim.Delay = 250 * time.Millisecond
		}
		lit.Animate(unit(in), anim)
	}).OnPointerMove(func(x, y float32) {
		along = y
		if at == edgeTop {
			along = x
		}
		h.Repaint()
	}).OnPointer(func(ev ui.PointerEvent) {
		switch ev.Kind {
		case ui.PointerPress:
			if ev.Button != 0 {
				return
			}
			pressed, last = true, ev.Window
			lit.Jump(1)
		case ui.PointerMove:
			if !pressed {
				return
			}
			delta := ev.Window.X - last.X
			if at == edgeTop {
				delta = ev.Window.Y - last.Y
			}
			last = ev.Window
			if delta != 0 {
				drag(delta)
				a.settings.Changed()
				a.changed()
			}
		case ui.PointerRelease, ui.PointerCancel:
			pressed = false
			lit.Animate(0, motionAnimation(motionShow))
		}
	})
	ui.Effect(func() { lit.Get(); a.uiChanges(); h.Repaint() })
	return h.Draw(func(p *ui.Painter, r ui.Rect) {
		k := lit.Peek()
		if k <= 0 {
			return
		}
		if at == edgeTop {
			r.H = 2
		} else {
			if at == edgeRight {
				r.X += r.W - 2
			}
			r.W = 2
		}
		if a.pal.card > 0 {
			start := r.Y
			if at == edgeTop {
				start = r.X
			}
			drawSeamLight(p, r, at == edgeTop, start+along, a.pal.accent.Alpha(k))
		} else {
			p.Fill(r, a.pal.accentDim.Alpha(k), 0)
		}
	})
}

func (a *app) titleBar() {
	c := ui.Current()
	row := ui.Row().Style(
		style.Height(func() style.Length { return style.Length(max(c.TitleBar().Get().Height, titleBarH)) }),
		style.Dynamic(func() style.Attr {
			a.uiChanges()
			bar := c.TitleBar().Get()
			right := bar.Right + 8
			if runtime.GOOS == "linux" && bar.Right > 0 {
				right = bar.Right - 2
			}
			attrs := style.Of(style.Padding(0, right, 0, bar.Left+10), style.BorderColor(a.pal.hairline()))
			if a.showsSidebarVibrancy() {
				attrs = style.Of(attrs, style.Background(a.pal.chrome))
			}
			return attrs
		}), style.Align(style.Center), style.BorderWidth(0, 0, 1, 0)).DragWindow()
	a.grained(row)
	right := func() bool { a.uiChanges(); return a.settings.SidebarRight }
	panelLeft := func() bool { a.uiChanges(); return a.panelSide() == "left" }
	sidebarButton := func(isRight bool) {
		icon := iconSidebar()
		if isRight {
			icon = iconSidebarRight()
		}
		a.iconButton(icon, a.withKey(locales.CmdViewSidebar(), "view.sidebar"), false).
			Selected(func() bool { a.uiChanges(); return !a.window.SidebarClosed }).
			OnClick(func() { a.toggleSidebar(); a.changed() })
	}
	terminalButton := func() {
		b := a.iconButton(iconTerminal(), a.withKey(locales.CmdViewTerminal(), "view.terminal"), false).
			Selected(func() bool { a.uiChanges(); return a.window.PanelOpen })
		if runtime.GOOS == "linux" {
			b.Style(style.Padding(1, 0, 0, 0))
		}
		b.OnClick(func() { a.togglePanel(); a.changed() })
	}
	row.Children(func() {
		ui.Row().Style(style.Basis(0), style.Grow(1), style.MinWidth(56), style.Gap(2)).Children(func() {
			if hostOS != "darwin" {
				a.iconButton(iconMenu(), locales.Menu(), false).Menu(a.appUIMenu)
			}
			ui.Show(panelLeft, terminalButton)
			ui.Show(func() bool { return !right() }, func() { sidebarButton(false) })
		})
		ui.Row().Style(style.Width(420), style.MaxWidth(style.Percent(68)), style.Shrink(1), style.MinWidth(140), style.Justify(style.Center), style.Align(style.Center)).Children(a.commandCenter)
		ui.Row().Style(style.Basis(0), style.Grow(1), style.MinWidth(56), style.Justify(style.End), style.Gap(2)).Children(func() {
			ui.Show(func() bool { return !panelLeft() }, terminalButton)
			ui.Show(right, func() { sidebarButton(true) })
		})
	})
}

// commandCenter names the document and folder, and opens quick open.
func (a *app) commandCenter() {
	c := ui.Current()
	b := ui.ButtonBase().Key("command-center").Style(style.Height(24), style.Width(style.Fill), style.Padding(0, 10),
		style.Gap(8), style.Radius(6), style.Justify(style.Center), style.Align(style.Center), style.BorderWidth(1), hoverFade,
		style.Background(style.Palette.Surface), style.BorderColor(style.Palette.Border),
		style.Hover(style.Background(style.Palette.SurfaceHover)), style.Pressed(style.Background(style.Palette.SurfacePressed))).
		Label(locales.QuickOpenLabel()).Tooltip(a.withKey(locales.QuickOpenLabel(), "go.quickOpen")).
		OnClick(func() { a.openQuick(""); a.changed() })
	name := ui.NewMemo(func() string {
		a.uiChanges()
		if t := a.activeTab(); t != nil {
			if t.ed != nil && t.ed.dirty() {
				return "● " + t.name()
			}
			return t.name()
		}
		return ""
	})
	folder := ui.NewMemo(func() string {
		a.uiChanges()
		if a.root == "" {
			return ""
		}
		if label, ok := folderTargetLabel(a.root); ok {
			return filepath.Base(hostPath(a.root)) + " [" + label + "]"
		}
		return filepath.Base(a.root)
	})
	size := b.Size()
	b.Children(func() {
		ui.Icon(iconSearch()).Style(style.FontSize(12), style.TextColor(style.Palette.TextMuted))
		ui.Text(func() string { return cmp.Or(name.Get(), folder.Get(), appName) }).
			Style(style.FontSize(12), style.FontWeight(550), style.TextColor(style.Palette.Text), style.SingleLine(true), style.Shrink(1)).
			ContentTransition(ui.ContentTransition{})
		ui.Show(func() bool {
			n, f := name.Get(), folder.Get()
			if n == "" || f == "" {
				return false
			}
			room := size.Get().Width - 48
			nw := c.ShapeText(n, style.Of(style.FontSize(12), style.FontWeight(550)), 0).Width
			return room > nw+c.ShapeText(f, style.FontSize(12), 0).Width
		}, func() {
			ui.Text(folder).Style(style.FontSize(12), style.TextColor(style.Palette.TextMuted), style.SingleLine(true), style.Shrink(1))
		})
	})
}

// iconButton is a small square button showing an icon and its tooltip.
func (a *app) iconButton(icon *ui.SVG, label string, on bool) ui.Element {
	return a.iconButtonOf(label, on, func(col style.Color) { ui.Icon(icon).Style(style.FontSize(15), style.TextColor(col)) })
}

func (a *app) iconButtonOf(label string, on bool, face func(col style.Color)) ui.Element {
	b := ui.ButtonBase().Style(style.Width(26), style.Height(24), style.Radius(5), style.Justify(style.Center), style.Align(style.Center),
		revealFade, style.Hover(style.Background(style.Palette.SurfaceHover)), style.Pressed(style.Background(style.Palette.SurfacePressed))).
		Label(label).Tooltip(label)
	col := style.Palette.TextMuted
	if on {
		col = style.Palette.Text
	}
	pressPose(b)
	b.Children(func() { face(col) })
	return b
}

// minColumnW is the least width a column is dragged to.
const minColumnW = 160

// minPanelW is the least width the panel is dragged to at a side.
const minPanelW = 160

// minColumnH is the least height of a column split below another: its tab
// strip and a few lines.
const minColumnH = 120

// columns mounts the current layout. Moving a tile within a group keeps
// its element and the editor or viewer it contains.
func (a *app) columns() {
	ui.DynamicOn(func() *tile { a.uiChanges(); return a.layout }, func(g *tile) {
		if g != nil {
			a.tileView(g)
		}
	})
}

func (a *app) tileView(g *tile) {
	box := ui.Row()
	if g.down {
		// Direction changes only by replacing a group in the split tree.
		box.Style(style.Direction(style.Vertical))
	}
	box.Key(g.id).Ref(&g.view).Style(style.Grow(1), style.MinHeight(0), style.MinWidth(0), style.Align(style.Stretch)).
		Children(func() {
			ui.For(func() []*tile { a.uiChanges(); return g.kids }, func(k *tile) int { return k.id }, func(k *tile) {
				visible := func() bool {
					a.uiChanges()
					return a.zoomed == nil || projectedChild(g, a.zoomed.node) == k
				}
				hasSeam := func() bool {
					a.uiChanges()
					return a.zoomed == nil && g.at(k) > 0
				}
				pane := ui.Column().Style(style.Basis(0), style.MinHeight(0), style.MinWidth(0),
					style.Grow(func() float32 { a.uiChanges(); return k.share() }),
					style.Dynamic(func() style.Attr {
						if !hasSeam() {
							return style.BorderWidth(0)
						}
						border := style.BorderWidth(0, 0, 0, 1)
						if g.down {
							border = style.BorderWidth(1, 0, 0, 0)
						}
						return style.Of(border, style.BorderColor(a.pal.border))
					})).Hidden(func() bool { return !visible() })
				pane.Children(func() {
					if k.col != nil {
						a.columnView(k.col)
					} else {
						a.tileView(k)
					}
					ui.Show(hasSeam, func() {
						at := edgeLeft
						if g.down {
							at = edgeTop
						}
						resize := func(delta float32, equal bool) {
							i := g.at(k)
							if i <= 0 {
								return
							}
							size := g.view.Bounds().W
							if g.down {
								size = g.view.Bounds().H
							}
							if size <= 0 {
								return
							}
							var total float32
							for _, child := range g.kids {
								total += child.share()
							}
							a.resizePanes(g.kids[i-1], k, size, total, delta, equal)
						}
						a.splitter(at, func(d float32) { resize(d, false) }).
							OnPointer(func(ev ui.PointerEvent) {
								if ev.Kind == ui.PointerPress && ev.Clicks == 2 && ev.Button == 0 {
									resize(0, true)
									a.changed()
								}
							})
					})
				})
			})
		})
}

// columnView keeps the body while its tab strip and visible page change.
func (a *app) columnView(col *column) {
	ui.Show(func() bool {
		a.uiChanges()
		return len(col.tabs) > 0 || col.locked || len(a.cols) >= 2
	}, func() { a.tabStrip(col) })
	ui.DynamicOn(func() *colTab { a.uiChanges(); return col.tab() }, func(tab *colTab) {
		if tab != nil && tab.term == nil && tab.tool == nil && tab.issue == nil && !tab.isPR() {
			ui.DynamicOn(func() breadcrumbContent {
				a.uiChanges()
				return a.breadcrumbContent(tab)
			}, func(breadcrumbContent) { a.breadcrumbs(col, tab) })
		}
	})
	body := ui.Box().Key("body").Ref(&col.body).Style(style.Grow(1), style.MinHeight(0)).
		TabStop(false).FocusRing(false).Label(func() string {
		a.uiChanges()
		if col.tab() == nil {
			return locales.EmptyColumn()
		}
		return ""
	})
	ui.Watch(func() bool { a.uiChanges(); return col.holds == holdAsked }, func(focus, _ bool) {
		if focus && a.carried == nil {
			col.takeFocus()
		}
	})
	body.OnFocus(func(focused bool) {
		if focused && col.holds == holdAsked {
			col.holds = holdHeld
		} else if !focused && col.holds == holdHeld {
			col.holds = holdNone
		}
		a.changed()
	})
	a.takeFiles(body, col)
	body.Children(func() {
		ui.Show(func() bool { a.uiChanges(); return len(col.tabs) == 0 }, func() {
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill)).Children(func() {
				ui.Show(func() bool { a.uiChanges(); return col.locked }, func() {
					ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Align(style.Center), style.Justify(style.Center), style.Gap(12)).Children(func() {
						ui.Text(locales.LockedColumn()).Style(style.FontSize(14), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }))
						ui.Column().Style(style.Width(180), style.MaxWidth(style.Percent(100))).Children(func() {
							a.welcomeAction(iconPlus(), locales.CmdViewNewTerminal(), "", func() {
								a.newTerminalTab(col, a.workDir(), true)
								a.changed()
							})
						})
					})
				}, func() { a.welcome(&col.welcome) })
			})
		})
		ui.For(func() []*colTab {
			a.uiChanges()
			shown := col.tab()
			var cached []*colTab
			for _, t := range col.tabs {
				if d := t.ed; t != shown && d != nil && d.paged == nil && d.areaCol == col {
					cached = append(cached, t)
				}
			}
			if len(cached) > keepTabs {
				slices.SortStableFunc(cached, func(x, y *colTab) int { return y.ed.seenBuild - x.ed.seenBuild })
				cached = cached[:keepTabs]
			}
			if shown != nil {
				cached = append(cached, shown)
			}
			return cached
		}, func(t *colTab) int { return t.id }, func(tab *colTab) {
			page := ui.Column().Key(tab.id).Style(style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0), style.Bottom(0)).
				Hidden(func() bool { a.uiChanges(); return col.tab() != tab })
			if tab.ed != nil {
				a.modeFade(page, tab.ed)
			}
			page.Children(func() { a.tabPage(col, tab) })
		})
		ui.Box().Style(style.Position(style.Absolute), style.Top(0), style.Left(0), style.Right(0), style.Bottom(0)).
			PassThrough(true).Ref(&col.dropOverlay).Draw(func(p *ui.Painter, r ui.Rect) {
			if !col.dropActive {
				return
			}
			_, _, mark := columnDropZone(col.dropAt, r)
			p.Fill(mark, a.pal.accent.Alpha(0.14), 0)
			p.Border(mark, a.pal.accentDim, 1, 0)
		})
	})
}

const keepTabs = 8

type breadcrumbContent struct {
	path, name, root, language, mode string
	theme                            *palette
	headings                         string
	scope                            [2]int
	scopeName                        [2]string
	hasReview                        bool
	preview                          *viewer
}

func (a *app) breadcrumbContent(t *colTab) breadcrumbContent {
	k := breadcrumbContent{path: t.path(), name: t.name(), root: a.root, theme: a.fade.to}
	d := t.ed
	if d == nil {
		return k
	}
	k.language, k.mode, k.preview = d.document.language, markdownMode(d), d.preview
	k.hasReview = a.settings.EditorAgentContext && len(a.review.notes) > 0
	if d.preview == nil && isCode(d.document) {
		s := d.buf.Snapshot()
		scope := d.scopesOf(s, s.LineAt(min(d.sel[1], s.Len())))
		for i, line := range scope[max(0, len(scope)-len(k.scope)):] {
			k.scope[i] = line
			k.scopeName[i] = scopeLabel(s, line)
		}
	}
	if o, chain := a.headingCrumbs(d); o != nil {
		var label strings.Builder
		for _, n := range chain {
			fmt.Fprintf(&label, "%d %s\n", n, o.label(n))
		}
		k.headings = label.String()
	}
	return k
}

type editorPage struct {
	preview *viewer
	unread  bool
	loading bool
	long    bool
	path    string
	error   string
}

// tabContent follows replacements that happen in place, such as a file
// identified as binary after the tab has already shown its loading page.
func tabContent(tab *colTab) any {
	switch {
	case tab.term != nil:
		return tab.term
	case tab.view != nil:
		return tab.view
	case tab.diff != nil:
		return tab.diff
	case tab.merge != nil:
		return tab.merge
	case tab.tool != nil:
		return tab.tool
	case tab.issue != nil:
		return tab.issue
	case tab.ed != nil:
		return tab.ed
	default:
		return nil
	}
}

func (a *app) tabPage(col *column, tab *colTab) {
	ui.Watch(func() bool {
		a.uiChanges()
		return col.tab() == tab && (a.zoomed == nil || col == a.zoomed)
	}, func(shown, _ bool) {
		if shown {
			if d := tab.ed; d != nil {
				a.builds++
				d.seenBuild = a.builds
			}
			return
		}
		a.hideTab(tab)
		a.releaseInactiveLivePreviews()
	})
	ui.DynamicOn(func() any { a.uiChanges(); return tabContent(tab) }, func(content any) {
		a.tabBody(col, tab, content)
	})
}

func (a *app) editorIsShown(d *editor) bool {
	for _, col := range a.cols {
		if tab := col.tab(); tab != nil && tab.ed == d && (a.zoomed == nil || a.zoomed == col) {
			return true
		}
	}
	return false
}

func (a *app) noteFrame(now time.Time) {
	if now != a.frameAt {
		a.frameAt = now
		a.frame++
	}
}

func (a *app) tabBody(col *column, tab *colTab, content any) {
	switch page := content.(type) {
	case *session:
		a.terminalView(page)
	case *viewer:
		a.viewerView(page, tab.name())
	case *diffView:
		a.diffViewUI(page)
		ui.Show(func() bool {
			a.uiChanges()
			return col == a.findCol && (!tab.isPR() || tab.diff.commit.pr.page == prChanges)
		},
			func() { a.diffFindView(page) })
	case *mergeView:
		a.mergeViewUI(page)
	case *toolView:
		a.toolViewUI(page)
	case *issueView:
		a.issueViewUI(page)
	case *editor:
		d := page
		ui.DynamicOn(func() editorPage {
			a.uiChanges()
			page := editorPage{
				preview: d.preview, unread: d.unread() && (d.preview == nil || d.preview.csv == nil),
				loading: d.sync == syncLoading, long: d.longLine > 0,
			}
			if page.unread {
				page.path = d.path
				if d.loadErr != nil {
					page.error = d.loadErr.Error()
				}
			}
			return page
		}, func(page editorPage) {
			switch {
			case page.unread:
				a.loadingView(col, d)
			case page.preview != nil:
				v := page.preview
				a.viewerView(v, tab.name())
				if v.markdown != nil {
					ui.Watch(func() bool { a.uiChanges(); return col == a.findCol && col.tab() == tab && a.find.open }, func(find, _ bool) {
						if find {
							a.findPreview = v.markdown
							a.searchPreview(v.markdown)
						}
					})
					ui.Show(func() bool { a.uiChanges(); return col == a.findCol }, func() { a.previewFindView(v) })
				}
			case page.long:
				a.longLineView(d)
			default:
				reviewing := func() bool { a.uiChanges(); return a.editorReviewActive(d) }
				ui.Column().Style(style.Grow(1), style.MinHeight(0)).Hidden(reviewing).Children(func() {
					d.areaCol = col
					a.editorView(d)
					a.hunkPeekView(d)
					a.reviewBoxView(d)
					a.agentContextView(d)
					ui.Show(func() bool { a.uiChanges(); return col == a.findCol && col.tab() == tab }, func() {
						a.findView(d)
					})
					a.vimLineView(d)
					a.wikiSuggestView(d)
					a.completionView(d)
				})
				ui.Show(reviewing, func() { a.editorReviewView(d) })
			}
		})
	}
}

func (a *app) hideTab(t *colTab) {
	if v := t.view; v != nil {
		v.suspendBitmap()
	}
	if d := t.ed; d != nil {
		a.hideEditor(d)
		d.livePane = livePane{}
		if v := d.preview; v != nil {
			if v.markdown != nil && a.findPreview == v.markdown {
				a.findPreview = nil
			}
			v.suspendBitmap()
			v.suspendMarkdownAssets()
		}
	}
}

func (a *app) releaseInactiveLivePreviews() {
	for _, d := range a.docs {
		if d.live != nil && !slices.ContainsFunc(d.views, func(ed *editor) bool { return ed.live && a.editorIsShown(ed) }) {
			d.releaseLivePreview()
		}
	}
}

func (a *app) hideEditor(d *editor) {
	if !d.hidden {
		d.hidden, d.hiddenY = true, d.vscroll.Y()
		d.areaKept = d.area.Valid()
		if d.paged != nil {
			if err := d.flushPagedEdit(); err != nil {
				a.fail("%s", err.Error())
			}
			return
		}
		if d.areaCol == nil {
			return // never shown: no area laid its lines out
		}
		snap := d.buf.Snapshot()
		g := a.geometry(d, snap.LineCount())
		top := g.at(d.vscroll.Y() - editorPadY)
		d.hiddenAt, _ = snap.LineRange(top)
		d.hiddenOff, d.hiddenFraction, d.hiddenPlaced = editorPadY+g.top(top)-d.vscroll.Y(), 0, true
	}
}

// dragItem is what is dragged to a column: one of its tabs, or of
// another's, a terminal of the panel, a file of the sidebar, or issues and
// pull requests of the GitHub view. tree is set for a file of the
// explorer, which moves to the folder of a row it is dropped on.
type dragItem struct {
	tab  *colTab
	term *session
	file *fileDrag
	link *linkDrag
	tree *treeDrag
}

// owns reports whether what was dragged is this window's to take: a tab or
// a terminal dragged from another window stays there, as its view binds
// controls of that window, as do issues and pull requests, of its
// repository, or a file, which opens in any.
func (a *app) owns(it dragItem) bool {
	switch {
	case it.file != nil:
		return true
	case it.link != nil:
		return it.link.from == a
	case it.term != nil:
		return slices.Contains(a.terms, it.term)
	case it.tab != nil:
		col, _ := a.locate(it.tab)
		return col != nil
	}
	return false
}

// dropInColumn puts what was dragged at place at of a column. A tab of
// another project opens its file there.
func (a *app) dropInColumn(it dragItem, col *column, at int) {
	if slices.Index(a.cols, col) < 0 {
		return
	}
	if from := a.carrier(it); from != nil {
		a.takeTab(from, it.tab, col, at, ui.Current().Modifiers()&ui.Alt != 0)
		return
	}
	if !a.owns(it) {
		return
	}
	switch {
	case it.file != nil:
		a.dropFile(it.file, col, at)
	case it.link != nil:
		a.dropLinks(it.link, col, at)
	case it.term != nil:
		a.terminalToColumn(it.term, col, at)
	case it.tab != nil:
		a.moveTab(it.tab, col, at)
	}
}

// dropBeside puts what was dragged in a pane of its own along an edge.
func (a *app) dropBeside(it dragItem, col *column, after, down bool) {
	if slices.Index(a.cols, col) < 0 {
		return
	}
	if from := a.carrier(it); from != nil {
		nc := a.splitTile(col.node, after, down)
		a.takeTab(from, it.tab, nc, 0, ui.Current().Modifiers()&ui.Alt != 0)
		if len(nc.tabs) == 0 {
			// It could not be opened.
			a.unsplit(col, nc)
		}
		return
	}
	if !a.owns(it) {
		return
	}
	if it.file != nil {
		a.dropFileBeside(it.file, col, after, down)
		return
	}
	if it.link != nil {
		a.dropLinksBeside(it.link, col, after, down)
		return
	}
	if from, _ := a.locate(it.tab); from == col && len(col.tabs) == 1 {
		return // it is the column
	}
	a.dropInColumn(it, a.splitTile(col.node, after, down), 0)
}

// takeFiles and the in-app drop target share one hit-tested region.
// The pointer's location chooses the split edge and the painted preview.
func (a *app) takeFiles(body ui.Element, col *column) {
	move := func(at ui.Point) {
		col.dropAt, col.dropActive = at, true
		col.dropOverlay.Repaint()
	}
	clear := func() {
		col.dropActive = false
		col.dropOverlay.Repaint()
	}
	body.OnDragMove(func(it dragItem, at ui.Point) {
		if a.owns(it) || a.carrier(it) != nil {
			move(at)
		} else {
			clear()
		}
	}).OnDragOver(func(_ dragItem, over bool) {
		if !over {
			clear()
		}
	}).OnDrop(func(it dragItem, at ui.Point) {
		if !a.owns(it) && a.carrier(it) == nil {
			return
		}
		direction, split, _ := columnDropZone(at, body.Bounds())
		if split {
			a.dropBeside(it, col, direction == edgeRight || direction == edgeBottom, direction == edgeTop || direction == edgeBottom)
		} else if it.file != nil {
			a.dropFileOnColumn(it.file, col)
		} else if it.link != nil {
			a.dropLinksOnColumn(it.link, col)
		} else {
			a.dropInColumn(it, col, len(col.tabs))
		}
		clear()
		a.changed()
	}).OnFileDragMove(move).OnFileDragOver(func(over bool) {
		col.filesOver = over
		if !over {
			clear()
		}
	}).OnFileDrop(func(paths []string) {
		direction, split, _ := columnDropZone(col.dropAt, body.Bounds())
		if split && col.dropActive {
			a.dropFilesBeside(paths, col, direction == edgeRight || direction == edgeBottom, direction == edgeTop || direction == edgeBottom)
		} else {
			a.dropOnColumn(paths, col)
		}
		clear()
		a.changed()
	})
}

func columnDropZone(at ui.Point, r ui.Rect) (edge, bool, ui.Rect) {
	x, y := at.X-r.X, at.Y-r.Y
	side, end := min(r.W/4, 140), min(r.H/4, 80)
	switch {
	case x < side:
		r.W /= 2
		return edgeLeft, true, r
	case x >= r.W-side:
		r.W /= 2
		r.X += r.W
		return edgeRight, true, r
	case y < end:
		r.H /= 2
		return edgeTop, true, r
	case y >= r.H-end:
		r.H /= 2
		r.Y += r.H
		return edgeBottom, true, r
	}
	return 0, false, r
}

// dropMark tints a pane that takes what is dragged over it.
func (a *app) dropMark() {
	ui.Box().Style(style.Position(style.Absolute), style.Top(0), style.Bottom(0), style.Left(0), style.Right(0), style.Background(a.pal.accent.Alpha(0.14)), style.BorderWidth(1), style.BorderColor(a.pal.accentDim)).PassThrough(true)

}

// breadcrumbs name the file a tab of column col shows and, in an editor,
// the blocks its caret is in. A folder of the file's path shows its files
// in a box, as clicked. An SVG has a button there to show it as a picture
// or as text.
func (a *app) breadcrumbs(col *column, t *colTab) {
	p := a.pal
	d := t.ed
	path := t.path()
	var parts []crumb
	if path != "" {
		col.pathCrumbs.update(path, a.root, homeDir())
		parts = col.pathCrumbs.parts
	} else if t.diff != nil && t.diff.commit != nil && t.diff.commit.pr != nil {
		parts = []crumb{{locales.PullRequest(), ""}, {t.name(), ""}}
	} else if t.diff != nil && t.diff.commit != nil && t.diff.commit.from != "" {
		parts = []crumb{{locales.Comparison(), ""}, {t.name(), ""}}
	} else if t.diff != nil && t.diff.commit != nil && t.diff.commit.rng != nil {
		parts = []crumb{{locales.Range(), ""}, {t.name(), ""}}
	} else if t.diff != nil && t.diff.commit != nil {
		parts = []crumb{{locales.DiffCommitName(git.ShortHash(t.diff.commit.hash)), ""}, {t.name(), ""}}
	} else {
		parts = []crumb{{t.name(), ""}}
	}
	if k := &a.crumbs; k.open && k.col == col && !a.crumbsValid() {
		a.closeCrumbs()
	}
	// The blocks the caret is in, after the file: the innermost two.
	var snap ui.TextSnapshot
	var scope []int
	if d != nil && d.preview == nil && isCode(d.document) {
		snap = d.buf.Snapshot()
		scope = d.scopesOf(snap, snap.LineAt(min(d.sel[1], snap.Len())))
		scope = scope[max(0, len(scope)-2):]
	}
	// In Markdown, the headings the reader is in.
	var heads *headingOutline
	var chain []int
	if t.diff == nil {
		heads, chain = a.headingCrumbs(d)
	}
	if k := &a.crumbs; k.open && k.heads && k.tab == t && k.at >= len(chain) {
		a.closeCrumbs()
	}
	// The symbols of a file go as its name does: with the name, in the tab
	// of another file, or with the text. Another column's box stays.
	if k := &a.crumbs; k.open && k.self && k.col == col && (k.tab != t || d == nil) {
		a.closeCrumbs()
	}
	ui.Row().Style(style.Height(crumbsH), style.Padding(0, 14), style.Gap(4), style.Align(style.Center), style.Background(p.editor), style.Overflow(style.Clip)).Children(func() {
		for i, part := range parts {
			last := i == len(parts)-1
			if last {
				icon, col := fileIcon(p, cmp.Or(path, part.name))
				switch {
				case t.diff != nil && t.diff.commit != nil && t.diff.commit.pr != nil:
					icon, col = iconPullRequest(), p.accent
				case t.diff != nil && t.diff.commit != nil:
					icon, col = iconCommit(), p.accent
				case t.diff != nil:
					icon, col = iconDiff(), p.changed
				}
				iconElement(icon, 13, col)
			}
			if part.dir != "" && t.diff == nil {
				// A folder: its files in a box below it.
				b := ui.ButtonBase().Key(col.pathCrumbs.keys[i]).Style(style.Height(crumbsH-6), style.Padding(0, 4), style.Margin(0, -4), style.Radius(4), style.Align(style.Center), style.NoShrink(true)).Label(col.pathCrumbs.labels[i])
				b.Style(style.Hover(style.Background(p.hover)))
				b.Style(hoverFade)
				b.Children(func() {
					col := p.muted
					ui.Text(part.name).Style(style.FontSize(12), style.SingleLine(true), style.TextColor(col))
				})
				b.OnClick(func() {
					a.openCrumbs(col, t, part.dir)
					a.changed()
				})
				a.crumbsBox(b, func(k *crumbsPicker) bool { return !k.heads && !k.self && k.tab == t && k.dir == part.dir })
			} else if last && d != nil {
				// The file itself: its symbols below it, as go to symbol
				// lists them.
				label := ""
				if path != "" {
					label = col.pathCrumbs.labels[i]
				} else {
					label = locales.CrumbsCurrentFileTip(part.name)
				}
				b := ui.ButtonBase().Key("crumb-file").Style(style.Height(crumbsH-6), style.Padding(0, 5), style.Margin(0, -5, 0, 0), style.Radius(4), style.Align(style.Center), style.Shrink(1), style.MinWidth(24)).Label(label)
				b.Style(style.Hover(style.Background(p.hover)))
				b.Style(hoverFade)
				b.Children(func() {
					// A long name, as a commit's subject, ends in an ellipsis.
					ui.Text(part.name).Style(style.FontSize(12), style.SingleLine(true), style.TextColor(p.text), style.Shrink(1), style.MinWidth(24))
				})
				b.OnClick(func() {
					a.openFileSymbols(col, t)
					a.changed()
				})
				a.crumbsBox(b, func(k *crumbsPicker) bool { return k.self && k.tab == t })
			} else {
				t := ui.Text(part.name).Style(style.FontSize(12), style.SingleLine(true), style.TextColor(p.muted), style.NoShrink(true))
				if last {
					// A long name, as a commit's subject, ends in an ellipsis.
					t.Style(style.TextColor(p.text), style.Shrink(1), style.MinWidth(24))
				}
			}
			if !last || len(scope) > 0 {
				ui.Icon(iconChevronRight()).Style(style.FontSize(11), style.TextColor(p.faint))
			}
		}
		a.headingCrumbsView(col, t, heads, chain)
		for i, line := range scope {
			label := scopeLabel(snap, line)
			b := ui.ButtonBase().Key(fmt.Sprintf("scope:%d", i)).Style(style.Height(crumbsH-6), style.Padding(0, 5), style.Radius(4), style.Align(style.Center), style.Shrink(1), style.MinWidth(0)).Label(locales.GoToScope(label))
			b.Style(style.Hover(style.Background(p.hover)))
			b.Style(hoverFade)
			b.Children(func() {
				ui.Text(label).Style(style.FontSize(12), style.Font(a.font.family), style.SingleLine(true), style.TextColor(p.muted))
			})
			b.OnClick(func() {
				a.queueEdit(d, func(d *editor) { a.jumpToScope(d, line) })
			})
			if i < len(scope)-1 {
				ui.Icon(iconChevronRight()).Style(style.FontSize(11), style.TextColor(p.faint))
			}
		}
		if d != nil && (canPreview(d.document) || a.settings.EditorAgentContext) {
			ui.Spacer()
			if a.settings.EditorAgentContext {
				a.reviewSendButton()
				if len(a.review.notes) > 0 {
					b := ui.ButtonBase().Key("agent-context-list").Style(style.Width(26), style.Height(crumbsH-6)).Style(style.Radius(4), style.Align(style.Center), style.Justify(style.Center)).Label(locales.AgentContextList()).Tooltip(locales.AgentContextList())
					b.Children(func() {
						ui.Icon(iconMore()).Style(style.FontSize(14), style.TextColor(p.muted))
					})
					b.Menu(a.reviewMenu)
				}
			}
			switch {
			case isMarkdown(d.document):
				a.markdownModeButtons(t, d)
			case isJSONL(d.document):
				a.jsonlModeButtons(t, d)
			case isCSV(d.document):
				a.csvModeButtons(t, d)
			case canPreview(d.document):
				a.previewButton(t, d)
			}
		}
		if t.diff != nil {
			ui.Spacer()
			ui.Dynamic(func() { a.uiChanges(); a.diffButtons(t) })
		}
	})
}

// previewButton switches between a document's preview and source.
func (a *app) previewButton(t *colTab, d *editor) {
	p := a.pal
	label, icon := a.withKey(locales.ShowPreview(), "view.togglePreview"), iconImage()
	if d.preview != nil {
		label, icon = a.withKey(locales.ShowSource(), "view.togglePreview"), iconFileCode()
	}
	b := ui.ButtonBase().Key("preview").Style(style.Height(crumbsH-4), style.Padding(0, 6), style.Radius(4), style.NoShrink(true), style.Align(style.Center)).Label(label).Tooltip(label)
	b.Style(style.Hover(style.Background(p.hover)))
	b.Style(hoverFade)
	pressPose(b)
	// The icon turns into the other's, the preview's or the source's.
	b.Children(func() {
		ui.Icon(icon).Style(style.FontSize(13), style.TextColor(p.muted)).ContentTransition(ui.ContentTransition{})
	})
	b.OnClick(func() {
		a.post(func() {
			a.setPreview(d, d.preview == nil)
			if col, i := a.locate(t); col != nil {
				a.activate(col, i, true)
			}
		})
	})
}

func (a *app) csvModeButtons(t *colTab, d *editor) {
	if d.preview != nil {
		return
	}
	label := a.withKey(locales.JsonlShowTable(), "view.togglePreview")
	a.iconButton(iconRows(), label, false).OnClick(func() {
		a.post(func() {
			if col, i := a.locate(t); col != nil {
				a.setPreview(d, true)
				a.activate(col, i, true)
			}
		})
	})
}

// markdownModeButtons choose how a Markdown document shows: its source,
// Live Preview or the Reading view, the one it shows marked.
func (a *app) markdownModeButtons(t *colTab, d *editor) {
	p := a.pal
	mode := markdownMode(d)
	modes := []struct {
		mode, label, cmd string
		icon             *ui.SVG
	}{
		{"", locales.MarkdownModeSource(), "view.toggleLivePreview", iconFileCode()},
		{"live", locales.MarkdownModeLive(), "view.toggleLivePreview", iconPencil()},
		{"reading", locales.MarkdownModeReading(), "view.togglePreview", iconFileText()},
	}
	ui.Row().Key("markdown-modes").Style(style.Height(crumbsH-4), style.Padding(1), style.Gap(1), style.Radius(5), style.Background(p.hover.Alpha(0.5)), style.Align(style.Center), style.NoShrink(true)).Label(locales.MarkdownModes()).Children(func() {
		for _, m := range modes {
			label := a.withKey(m.label, m.cmd)
			on := m.mode == mode
			b := ui.ButtonBase().Key("mode:"+m.mode).Style(style.Height(crumbsH-6), style.Padding(0, 6), style.Radius(4), style.Align(style.Center)).Label(label).Tooltip(label).Selected(on)
			col := p.muted
			if on {
				col = p.text
				b.Style(style.Background(p.editor))
			}
			b.Style(hoverFade, style.Hover(style.Background(p.hover)))
			pressPose(b)
			b.Children(func() {
				ui.Icon(m.icon).Style(style.FontSize(13), style.TextColor(col))
			})
			b.OnClick(func() {
				if on {
					return
				}
				mode := m.mode
				a.post(func() {
					if col, i := a.locate(t); col != nil {
						a.activate(col, i, true)
					}
					a.setMarkdownMode(mode)
				})
			})
		}
	})
}

// statusVisibility is which of the parts of the status bar that can go
// show.
type statusVisibility struct {
	branchLabel   bool
	gitSyncCounts bool
	prDetail      bool // the checks and the review after the number
	folder        bool
	terminal      bool
	lines         bool
	indent        bool
	encoding      bool
	eol           bool
	language      bool
}

type statusLabels struct {
	locale   string
	fit, row int
	position string
	fitLines string
	lines    string
}

func (s *statusLabels) setLocale() locales.Messages {
	locale := i18n.Locale()
	if s.locale != locale {
		*s = statusLabels{locale: locale}
	}
	return locales.In(locale)
}

func (s *statusLabels) widthLabels(n int) (position, lines string) {
	text := s.setLocale()
	if s.fit != n || s.position == "" {
		s.fit, s.position, s.fitLines = n, text.StatusPos(n, 999), text.LinesCount(n)
	}
	return s.position, s.fitLines
}

func (s *statusLabels) lineLabel(n int) string {
	text := s.setLocale()
	if s.row != n || s.lines == "" {
		s.row, s.lines = n, text.LinesCount(n)
	}
	return s.lines
}

// statusFit returns which parts of the status bar show in width: as the
// window narrows, the least needed go first, each only once the bar
// would not hold it. The position is measured at its widest, so that the
// parts stay as the caret moves.
func (a *app) statusFit(width float32) statusVisibility {
	measure := func(s string, icon bool) float32 {
		w := ui.ShapeText(s, style.Of(style.FontSize(11.5), style.FontFeatures("tnum")), 0).Width
		w += 2*6 + 2 // the item's padding, and the gap after it
		if icon {
			w += 12 + 5
		}
		return w
	}
	var v statusVisibility
	used := float32(2 * 6)
	type part struct {
		on *bool
		w  float32
	}
	// In the order they go.
	var room [12]part
	parts := room[:0]
	add := func(on *bool, w float32) { parts = append(parts, part{on, w}) }
	if m := a.themeMascot(); m != nil {
		w, _ := m.size(1)
		used += w + 12 + 2
	}
	if busy := a.repository().git.label(); busy != "" {
		used += measure(busy, true)
	}
	if a.conn != nil {
		used += measure(remoteTargetLabel(a.conn), true) + 2
		if l := portsLabel(a.conn.Forwards()); l != "" {
			used += measure(l, true)
		}
	}
	if x := a.transferText(); x != "" {
		used += measure(x, true)
	}
	if k := len(a.review.notes); k > 0 {
		used += measure(fmt.Sprint(k), true)
	}
	if len(a.chord) > 0 {
		used += measure(locales.ChordWaiting(strings.Join(chordCaps(a.chord), " ")), true)
	}
	folder := func() {
		if a.root != "" {
			label := filepath.Base(a.root)
			if len(a.repositories.contexts) > 1 {
				label = a.repositoryLabel()
			}
			add(&v.folder, measure(label, true))
		}
	}
	t := a.activeTab()
	switch d := a.activeEditor(); {
	case a.activeViewer() != nil, t != nil && t.diff != nil, d == nil:
		folder()
	case t != nil && t.term != nil:
		folder()
		dir, size := t.term.term.Dir(), ""
		if cols, rows := t.term.term.Size(); cols > 0 {
			size = fmt.Sprintf("%d × %d", cols, rows)
		}
		if dir != "" || size != "" {
			add(&v.terminal, measure(shortenHome(dir), true)+measure(size, false))
		}
	default:
		snap := d.buf.Snapshot()
		n := snap.LineCount()
		position, lines := a.status.widthLabels(n)
		used += measure(position, false)
		if a.prefs().Vim {
			// The mode's badge, and the keys typed after it.
			used += measure(d.vim.mode.String(), false) + 2*6
			if k := d.vim.pending(); k != "" {
				used += measure(k, false)
			}
			if a.vimRec != 0 {
				used += measure(locales.VimRecording(string(a.vimRec)), false) + 6 + 5
			}
			if m := a.vimMsg; m.text != "" && time.Since(m.at) < vimMessageFor {
				used += min(measure(m.text, false), 420) + 6
			}
		}
		if d.diskGone {
			used += measure(locales.DeletedOnDisk(), true)
		}
		eol := lineEndingLabel(d.ending)
		add(&v.encoding, measure(d.encoding.label(), false))
		folder()
		add(&v.lines, measure(lines, false))
		add(&v.eol, measure(eol, false))
		add(&v.indent, measure(d.indent.String(), false))
		add(&v.language, measure(documentLanguageName(d.document), false))
	}
	if a.host.account() != "" {
		used += syncStatusW
	}
	if version := a.host.update(); version != "" {
		used += measure(version, true)
	}
	if pr := a.repository().currentPR(); pr != nil {
		// The number stays, as the branch's icon does.
		number := measure("#"+strconv.Itoa(pr.Number), false)
		used += number
		add(&v.prDetail, measure(prBadgeLabel(pr), false)-number+4*4)
	} else if _, ok := a.repository().headChecks(); ok {
		used += 2*6 + 11 // the icon of HEAD's checks
	}
	if repo := a.repository(); repo.gitSyncVisible() {
		used += 2*6 + 12 + 2 // the sync icon stays beside the branch
		if label := repo.gitSyncLabel(); label != "" {
			add(&v.gitSyncCounts, measure(label, false)-2*6-2+5)
		}
	}
	if a.branch() != "" {
		used += 2*6 + 12 + 2 // its icon, which stays
		add(&v.branchLabel, measure(a.branch(), false)-2*6-2+5)
	}
	for _, p := range parts {
		*p.on = true
		used += p.w
	}
	for _, p := range parts {
		if used <= width {
			break
		}
		*p.on = false
		used -= p.w
	}
	return v
}

// gitSyncStatus is separate from the branch menu so syncing needs one
// click. The icon remains when the bar is too narrow for the counts.
func (a *gitContext) gitSyncStatus(showCounts bool) {
	if !a.gitSyncVisible() {
		return
	}
	p, g := a.app.pal, a.git
	label, tip, icon := locales.GitSync(), locales.GitSyncTip(g.status.Upstream), iconRefresh()
	if g.status.Upstream == "" {
		label, tip, icon = locales.ScmPublishBranch(), locales.ScmPublishBranch(), iconPush()
	}
	if busy := g.label(); busy != "" {
		tip = busy
	}
	b := ui.ButtonBase().Key("status:git-sync").Style(style.Height(statusBarH-6), style.Padding(0, 6), style.Gap(5), style.Radius(4), style.Align(style.Center)).Label(label).Tooltip(tip).Disabled(!g.canMutate())
	b.Style(style.Hover(style.Background(p.hover)))
	b.Style(hoverFade)
	b.Children(func() {
		ui.Icon(icon).Style(style.FontSize(12), style.TextColor(p.statusFg))
		if counts := a.gitSyncLabel(); showCounts && counts != "" {
			ui.Text(counts).Style(style.FontSize(11.5), style.TextColor(p.statusFg), style.SingleLine(true))
		}
	})
	b.OnClick(func() {
		a.gitSync()
	})
}

// vimBadge shows vim mode's mode in the status bar, as a badge colored
// by it: plain in normal mode, the accent in insert mode, and the color
// of a change in visual mode; then the keys of a command typed so far.
func (a *app) vimBadge(v *vimState, text func(string) ui.Element) {
	p := a.pal
	bg, fg := p.text.Alpha(0.09), p.statusFg
	switch {
	case v.mode == vimInsert:
		bg, fg = p.fill, p.fillText
	case v.mode.visual():
		bg, fg = p.modified.Alpha(0.22), p.modifiedFg
	}
	row := ui.Row().Key("status:vim").Style(style.Height(statusBarH), style.Padding(0, 6), style.Gap(6), style.Align(style.Center))
	row.Children(func() {
		ui.Text(v.mode.String()).Style(style.FontSize(10.5), style.FontWeight(650), style.LetterSpacing(0.6), style.TextColor(fg), style.SingleLine(true), style.Padding(1, 6), style.Radius(4), style.Background(bg))
		if a.vimRec != 0 {
			// A register recording, as vim says: a red dot, and its name.
			ui.Row().Key("status:vim-rec").Style(style.Gap(5), style.Align(style.Center)).
				Style(dotPop).
				Children(func() {
					ui.Box().Style(style.Width(6), style.Height(6), style.Radius(3), style.Background(p.dangerFg))
					ui.Text(locales.VimRecording(string(a.vimRec))).Style(style.FontSize(11.5), style.TextColor(p.dangerFg), style.SingleLine(true))
				})
		}
		if k := v.pending(); k != "" {
			text(k)
		}
		// What the last command said, as a search that went round, for a
		// moment; an error in the color of one.
		if m := a.vimMsg; m.text != "" && time.Since(m.at) < vimMessageFor {
			col := p.statusFg
			if m.err {
				col = p.dangerFg
			}
			ui.Text(m.text).Key("status:vim-msg").Style(style.FontSize(11.5), style.TextColor(col), style.SingleLine(true), style.MaxWidth(420)).
				Style(revealFade).
				ContentTransition(ui.ContentTransition{})
		}
	})
}

func (a *app) statusBar() {
	c := ui.Current()
	p := a.pal
	bar := ui.Row().Style(style.Height(statusBarH), style.Padding(0, 6), style.Gap(2), style.Align(style.Center), style.Background(p.status), style.BorderColor(p.hairline()), style.BorderWidth(1, 0, 0, 0))
	a.grained(bar)
	bar.Children(func() {
		ui.Dynamic(func() {
			a.uiChanges()
			p, repo := a.pal, a.repository()
			visible := a.statusFit(c.Size().Get().Width)
			// Its digits are of one width, so that the caret's line and column,
			// changing with each key, do not shift the items after them.
			text := func(s string) ui.Element {
				return ui.Text(s).Style(style.FontSize(11.5), style.FontFeatures("tnum"), style.TextColor(p.statusFg), style.SingleLine(true))
			}
			// item is a part of the bar, a button when it does something.
			item := func(key, label, tip string, icon *ui.SVG, fn func()) {
				if fn == nil {
					// It does nothing, but tells what it is under the pointer, as
					// the plugins' items do.
					r := ui.Row().Key("status:"+key).Style(style.Height(statusBarH), style.Padding(0, 6), style.Gap(5), style.Align(style.Center))
					if tip != "" {
						r.Label(tip).Tooltip(tip)
					}
					r.Children(func() {
						if icon != nil {
							ui.Icon(icon).Style(style.FontSize(12), style.TextColor(p.statusFg))
						}
						text(label)
					})
					return
				}
				b := ui.ButtonBase().Key("status:"+key).Style(style.Height(statusBarH-6), style.Padding(0, 6), style.Gap(5), style.Radius(4), style.Align(style.Center)).Label(tip).Tooltip(tip)
				b.Style(style.Hover(style.Background(p.hover)))
				b.Style(hoverFade)
				b.Children(func() {
					if icon != nil {
						ui.Icon(icon).Style(style.FontSize(12), style.TextColor(p.statusFg))
					}
					text(label)
				})
				b.OnClick(func() {
					fn()
				})
			}
			// menuItem is a part of the bar that opens a menu.
			menuItem := func(show bool, key, label, tip string, build func(m *ui.Menu)) {
				if !show {
					return
				}
				b := ui.ButtonBase().Key("status:"+key).Style(style.Height(statusBarH-6), style.Padding(0, 6), style.Radius(4), style.Align(style.Center)).Label(tip).Tooltip(tip)
				b.Style(style.Hover(style.Background(p.hover)))
				b.Style(hoverFade)
				b.Children(func() { text(label) })
				b.Menu(build)
			}
			if m := a.themeMascot(); m != nil {
				a.statusMascot(m)
			} else {
				// None shows: a repaint of the frame before, which had one,
				// may have set it moving as the theme changed.
				a.mascot = mascotState{}
			}
			a.remoteStatus(text)
			a.portsStatus(text)
			if b := repo.branch(); b != "" {
				bb := ui.ButtonBase().Key("status:branch").Style(style.Height(statusBarH-6), style.Padding(0, 6), style.Gap(5), style.Radius(4), style.Align(style.Center)).Label(locales.BranchLabel(b)).Tooltip(locales.BranchStatusTip(b)).Disabled(!repo.git.canMutate())
				bb.Style(style.Hover(style.Background(p.hover)))
				bb.Style(hoverFade)
				bb.Children(func() {
					ui.Icon(iconBranch()).Style(style.FontSize(12), style.TextColor(p.statusFg))
					if visible.branchLabel {
						// Switched to another, the name rolls to it.
						text(b).ContentTransition(ui.ContentTransition{})
					}
				})
				bb.OnClick(func() {
					repo.openBranchPicker()
				})
				repo.prBadge(true, !visible.prDetail)
				repo.headChecksBadge()
			}
			repo.gitSyncStatus(visible.gitSyncCounts)
			a.transferStatus(text)
			if busy := hcBusy(); busy != "" {
				ui.Row().Key("status:hc").Style(style.Height(statusBarH), style.Padding(0, 6), style.Gap(5), style.Align(style.Center)).Style(revealFade).Children(func() {
					ui.Spinner().Style(style.Width(11), style.Height(11))
					text(busy)
				})
			}
			if busy := repo.git.label(); busy != "" && a.settings.Theme == themeClaude {
				a.claudeSpinner(busy)
			} else if busy != "" {
				ui.Row().Key("status:busy").Style(style.Height(statusBarH), style.Padding(0, 6), style.Gap(5), style.Align(style.Center)).Children(func() {
					// In a theme with a character, it hops for it instead.
					if a.themeMascot() == nil {
						ui.Spinner().Style(style.Width(11), style.Height(11))
					}
					text(busy)
				})
			}
			if len(a.chord) > 0 {
				item("chord", locales.ChordWaiting(strings.Join(chordCaps(a.chord), " ")), "", iconKeyboard(), nil)
			}
			if a.root != "" && visible.folder {
				if len(a.repositories.contexts) > 1 {
					a.repositoryButton(true)
				} else if a.conn != nil {
					item("folder", filepath.Base(hostPath(a.root)), "", iconFolder(), nil)
				} else {
					item("folder", filepath.Base(a.root), revealFolderLabel(shortenHome(a.root)), iconFolder(), func() { a.host.reveal(a.root) })
				}
			}
			a.reviewStatus(text)
			a.pluginStatusItems(false, item, text)
			ui.Spacer()
			a.pluginStatusItems(true, item, text)
			// Settings sync is last, at the right, whatever shows before it,
			// and a new version of Lidelle before it.
			if v := a.host.update(); v != "" {
				defer item("update", v, locales.UpdateAvailable(v), iconUpdate(), a.host.installUpdate)
			}
			if v := a.activeViewer(); v != nil {
				a.viewerStatus(v, item, text)
				return
			}
			if t := a.activeTab(); t != nil && t.diff != nil {
				if s := t.diff.diffStatus(); s != "" {
					item("diff", s, "", iconDiff(), nil)
				}
				return
			}
			if t := a.activeTab(); t != nil && t.term != nil {
				// A terminal: where its shell is, and its size in cells.
				term := t.term.term
				if dir := term.Dir(); dir != "" && visible.terminal {
					item("cwd", shortenHome(dir), "", iconTerminal(), nil)
				}
				if cols, rows := term.Size(); cols > 0 && visible.terminal {
					item("size", fmt.Sprintf("%d × %d", cols, rows), "", nil, nil)
				}
				return
			}
			d := a.activeEditor()
			if d == nil {
				return
			}
			if d.diskGone {
				ui.Row().Style(style.Padding(0, 6), style.Gap(5), style.Align(style.Center)).Children(func() {
					ui.Icon(iconTrash()).Style(style.FontSize(12), style.TextColor(p.danger))
					text(locales.DeletedOnDisk()).Style(style.TextColor(p.dangerFg))
				})
			}
			snap := d.buf.Snapshot()
			lineBase, columnBase, lineCount := 0, 0, snap.LineCount()
			if s := d.pageView; s != nil {
				snap = s.buf.Snapshot()
				lineBase, columnBase = s.line, s.column
				lineCount = max(lineBase+snap.LineCount(), d.pagedLineCount())
			}
			caret := min(d.caret, snap.Len())
			if d.paged == nil && a.prefs().Vim && d.vim.mode.visual() {
				caret = vimCursor(d, snap)
			}
			line := snap.LineAt(caret)
			s, _ := snap.LineRange(line)
			col := d.indent.columns(snap.Slice(s, caret))
			if line == 0 {
				col += columnBase
			}
			pos := locales.StatusPos(lineBase+line+1, col+1)
			if len(d.cursors) > 0 {
				pos += locales.StatusSelections(len(d.cursors) + 1)
			} else if n := abs(d.sel[1] - d.sel[0]); n > 0 {
				pos += locales.StatusSelected(n)
			}
			if d.paged == nil && a.prefs().Vim {
				a.vimBadge(&d.vim, text)
			}
			item("pos", pos, a.withKey(locales.GoToLineLabel(), "go.line"), nil, func() { a.openQuick(":") })
			if visible.lines {
				item("lines", a.status.lineLabel(lineCount), "", nil, nil)
			}
			menuItem(visible.indent, "indent", d.indent.String(), locales.Indentation(), func(m *ui.Menu) {
				m.Item(locales.CmdSelIndentTabs()).Checked(d.indent.tabs).OnClick(func() {
					d.setIndentStyle(indentStyle{tabs: true})
				})
				for _, n := range []int{2, 4, 8} {
					m.Item(locales.CmdSelIndentSpaces(n)).Checked(!d.indent.tabs && d.indent.size == n).OnClick(func() {
						d.setIndentStyle(indentStyle{size: n})
					})
				}
				m.Separator()
				m.Item(locales.ConvertToTabs()).OnClick(func() {
					a.editActive(func(d *editor) { reindent(d, indentStyle{tabs: true}) })()
				})
				m.Item(locales.ConvertToSpaces()).OnClick(func() {
					size := d.indent.cols()
					a.editActive(func(d *editor) { reindent(d, indentStyle{size: size}) })()
				})
			})
			if visible.encoding {
				item("enc", d.encoding.label(), "", nil, nil)
			}
			eol := lineEndingLabel(d.ending)
			menuItem(visible.eol, "eol", eol, locales.LineEndings(), func(m *ui.Menu) {
				for _, ending := range []kerneltext.LineEnding{kerneltext.LF, kerneltext.CRLF, kerneltext.CR} {
					if d.paged != nil && ending == kerneltext.CR {
						continue
					}
					m.Item(lineEndingLabel(ending)).Checked(d.ending == ending).OnClick(func() {
						d.ending = ending
					})
				}
			})
			if visible.language {
				item("lang", documentLanguageName(d.document), locales.CmdEditorChangeLanguage(), nil, a.openLanguagePicker)
			}
		})
		a.syncStatus()
	})
}

func abs(n int) int {
	if n < 0 {
		return -n
	}
	return n
}

//go:embed welcome-logo.png
var welcomeLogo []byte

var logo = sync.OnceValue(func() *ui.Bitmap {
	art, err := ui.DecodeBitmap(welcomeLogo)
	if err != nil {
		panic(err)
	}
	return art
})

var releaseWelcomePixels = sync.OnceFunc(func() { logo().ReleasePixels() })

func (a *app) welcomeArtwork() {
	c := ui.Current()
	art := logo()
	shown := false
	ui.Box().Style(style.Width(52), style.Height(52), style.Radius(52.0*185/824), style.Overflow(style.Clip)).
		Draw(func(p *ui.Painter, r ui.Rect) {
			p.Image(art, r, ui.FillBox)
			if !shown {
				shown = true
				c.Post(releaseWelcomePixels)
			}
		})
}

// welcome shows while no file is open: what to start with, and the
// folders opened last.
// scroll is where it scrolls, the empty column's own.
func (a *app) welcome(scroll *ui.Element) {
	c := ui.Current()
	p := a.pal

	// Centered in the view, and scrolled when the window is too short.
	page := ui.ScrollView().Key("welcome").Ref(scroll).Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }))
	page.Draw(func(pt *ui.Painter, r ui.Rect) {
		if a.settings.Theme == themeMatrix {
			a.drawRain(pt, r, a.blurred || c.Preferences().ReduceMotion)
		}
	})
	size := page.Size()
	page.Children(func() {
		ui.Column().Style(style.Width(style.Fill), style.MinHeight(func() style.Length { return style.Length(size.Get().Height) }), style.Align(style.Center), style.Justify(style.Center)).Style(style.Padding(40, 24, 64)).Children(func() {
			content := ui.Column().Style(style.Width(380), style.MaxWidth(style.Percent(100)), style.Gap(32))
			// The Matrix theme puts a card between the text and the rain.
			content.Style(style.Dynamic(func() style.Attr {
				a.uiChanges()
				if a.settings.Theme != themeMatrix {
					return style.Of()
				}
				return style.Of(style.Width(380+2*24), style.Padding(24), style.Radius(12), style.Background(a.pal.editor.Alpha(0.88)), style.BorderWidth(1), style.BorderColor(a.pal.border))
			}))
			content.Children(func() {
				// Inset as the rows below, so the logo lines up with their icons.
				riseIn(ui.Row().Key("welcome:head").Style(style.Padding(0, 10), style.Gap(16), style.Align(style.Center)), 0).Children(func() {
					ui.DynamicOn(func() *mascot { a.uiChanges(); return a.themeMascot() }, func(m *mascot) {
						if m == nil {
							a.welcomeArtwork()
						} else {
							a.welcomeMascot(m)
						}
					})
					ui.Column().Style(style.Gap(3)).Children(func() {
						ui.Text(appName).Style(style.FontSize(26), style.FontWeight(600), style.LetterSpacing(-0.3),
							style.TextColor(func() style.Color { a.uiChanges(); return a.pal.text }))
						ui.Text(locales.WelcomeTagline()).Style(style.FontSize(13),
							style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }))
					})
				})
				ui.DynamicOn(func() string { a.uiChanges(); return a.host.update() }, func(version string) {
					if version != "" {
						a.welcomeSection(locales.WelcomeUpdate(), 30*time.Millisecond, func() {
							a.welcomeAction(iconUpdate(), locales.UpdateAvailable(version), "", a.host.installUpdate)
						})
					}
				})
				a.welcomeSection(locales.WelcomeStart(), 60*time.Millisecond, func() {
					ui.Show(func() bool { a.uiChanges(); return a.root == "" }, func() {
						a.welcomeAction(iconFolderOpen(), locales.CmdFileOpenFolder(), a.keyHint("file.openFolder"), a.chooseFolder)
						if remoteSupported {
							a.welcomeAction(iconServer(), locales.CmdRemoteConnect(), a.keyHint("remote.connect"), a.openRemotePicker)
						}
						ui.Show(func() bool { a.uiChanges(); return wslAvailable() }, func() {
							a.welcomeAction(iconTerminal(), locales.CmdWSLOpenFolder(), "", a.openWSLPicker)
						})
					}, func() {
						a.welcomeAction(iconFileSearch(), locales.CmdGoQuickOpen(), a.keyHint("go.quickOpen"), func() { a.openQuick("") })
						a.welcomeAction(iconSearch(), locales.CmdEditFindInFiles(), a.keyHint("edit.findInFiles"), func() { a.showSearch(false) })
					})
					a.welcomeAction(iconCommand(), locales.CmdGoCommands(), a.keyHint("go.commands"), func() { a.openQuick(">") })
					a.welcomeAction(iconFilePlus(), locales.CmdFileNew(), a.keyHint("file.new"), a.newFile)
					a.welcomeAction(iconTerminal(), locales.CmdViewTerminal(), a.keyHint("view.terminal"), a.togglePanel)
					a.welcomeAction(iconSidebar(), locales.CmdViewSidebar(), a.keyHint("view.sidebar"), a.toggleSidebar)
					a.welcomeAction(iconSparkles(), locales.CmdViewSelectTheme(), a.keyHint("view.selectTheme"), a.openThemePicker)
					ui.Show(func() bool {
						a.uiChanges()
						return a.host.account() == "" && a.settings.Path() != ""
					}, func() {
						a.welcomeAction(iconCloud(), locales.CmdAccountSignIn(), "", func() { a.host.signIn() })
					})
				})
				const recentLimit = 6
				type recentContent struct {
					folders [recentLimit]string
					count   int
				}
				ui.DynamicOn(func() recentContent {
					a.uiChanges()
					var content recentContent
					if a.root == "" {
						recent := a.settings.RecentExcept("")
						copy(content.folders[:], recent)
						content.count = len(recent)
					}
					return content
				}, func(recent recentContent) {
					if recent.count == 0 {
						return
					}
					a.welcomeSection(locales.WelcomeRecent(), 120*time.Millisecond, func() {
						for _, dir := range recent.folders[:min(recentLimit, recent.count)] {
							r := ui.ButtonBase().Key("recent:"+dir).Style(style.Width(style.Fill), style.Height(welcomeRowH), style.Padding(0, 10), style.Radius(6), style.Gap(10), style.Justify(style.Start), style.Align(style.Center)).Label(locales.RecentOpenLabel(dir)).Tooltip(shortenHome(dir))
							r.Style(style.Hover(style.Background(p.hover)))
							r.Style(hoverFade)
							r.Children(func() {
								icon := iconFolder()
								if remote.Is(dir) {
									icon = iconServer()
								}
								ui.Icon(icon).Style(style.FontSize(15), style.TextColor(p.accent))
								ui.Text(filepath.Base(dir)).Style(style.FontSize(13), style.TextColor(p.text), style.SingleLine(true), style.NoShrink(true))
								ui.Text(shortenHome(filepath.Dir(dir))).Style(style.FontSize(12), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1))
							})
							// With Cmd, in a window of its own.
							r.OnShortcut(ui.Cmd, ui.KeyEnter, func() { a.host.newWindow(dir) }).OnClick(func() {
								if c.Modifiers()&ui.Cmd != 0 {
									a.host.newWindow(dir)
								} else {
									a.switchFolder(dir)
									a.changed()
								}
							})
						}
						// The rest, in Open Recent's picker.
						if recent.count > recentLimit {
							a.welcomeAction(iconMore(), locales.MenuOpenRecentMore(), a.keyHint("file.openRecent"), a.openRecentPicker)
						}
					})
				})
			})
		})
	})
}

// welcomeRowH is the height of every row of the welcome page, with keys
// or without, so that they keep one rhythm.
const welcomeRowH = 30

// welcomeSection is a titled group of the welcome page.
// It rises in after delay as the page shows.
func (a *app) welcomeSection(title string, delay time.Duration, rows func()) {
	riseIn(ui.Column().Key("welcome:"+title).Style(style.Gap(2)), delay).Children(func() {
		// As the sidebar titles its views.
		ui.Text(strings.ToUpper(title)).Style(style.FontSize(11), style.FontWeight(600), style.LetterSpacing(0.7),
			style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.Padding(0, 10, 6))
		rows()
	})
}

// welcomeAction is a row of the welcome page that runs a command: its
// icon, its name and its keys.
func (a *app) welcomeAction(icon *ui.SVG, label, keys string, fn func()) {
	r := ui.ButtonBase().Key("action:"+label).Style(style.Width(style.Fill), style.Height(welcomeRowH), style.Padding(0, 10), style.Radius(6), style.Gap(10), style.Justify(style.Start), style.Align(style.Center)).Label(label)
	r.Style(hoverFade, style.Dynamic(func() style.Attr {
		a.uiChanges()
		return style.Hover(style.Background(a.pal.hover))
	}))
	r.Children(func() {
		ui.Icon(icon).Style(style.FontSize(15), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }))
		ui.Text(label).Style(style.FontSize(13), style.TextColor(func() style.Color { a.uiChanges(); return a.pal.text }), style.Grow(1), style.SingleLine(true))
		a.keycaps(keys)
	})
	r.OnClick(func() {
		fn()
	})
}

// keycaps shows keys as the caps of a keyboard.
func (a *app) keycaps(keys string) { a.caps(splitCaps(keys)) }

// splitCaps splits keys as keyText writes them into their caps: those of
// "Ctrl+Shift+P" at the pluses, those of "⇧⌘P" a symbol each, with a
// named key, as "esc" or "F3", one cap, and the strokes of a chord apart
// by spaces one after the other.
func splitCaps(keys string) []string {
	var caps []string
	for _, stroke := range strings.Fields(keys) {
		if len(stroke) > 1 && strings.Contains(stroke, "+") {
			// The key may be "+" itself, after the modifiers.
			plus := strings.HasSuffix(stroke, "++")
			for _, k := range strings.Split(strings.TrimSuffix(stroke, "++"), "+") {
				if k != "" {
					caps = append(caps, k)
				}
			}
			if plus {
				caps = append(caps, "+")
			}
			continue
		}
		word := ""
		for _, r := range stroke {
			if r < utf8.RuneSelf && (unicode.IsLetter(r) || unicode.IsDigit(r)) {
				word += string(r)
				continue
			}
			if word != "" {
				caps, word = append(caps, word), ""
			}
			caps = append(caps, string(r))
		}
		if word != "" {
			caps = append(caps, word)
		}
	}
	return caps
}

// caps shows keys as the caps of a keyboard.
func (a *app) caps(caps []string) {
	p := a.pal
	ui.Row().Style(style.Gap(3), style.NoShrink(true)).Children(func() {
		for _, k := range caps {
			ui.Text(k).Style(style.FontSize(11), style.TextColor(p.muted), style.TextAlign(style.Center), style.MinWidth(18), style.Height(18), style.Radius(4), style.Background(p.hover), style.BorderWidth(1), style.BorderColor(p.border)).Style(style.Padding(1, 4, 0))
		}
	})
}

func (a *app) toggleSidebar() {
	a.window.SidebarClosed = !a.window.SidebarClosed
	a.settings.Changed()
}

// toggleSidebarRight moves the sidebar to the other side of the editors.
func (a *app) toggleSidebarRight() {
	a.settings.SidebarRight = !a.settings.SidebarRight
	a.settings.Changed()
}

// togglePanel shows or hides the terminal panel, starting a terminal the
// first time it shows.
func (a *app) togglePanel() {
	w := a.window
	if w.PanelOpen && a.focus != paneTerminal && a.panelTerm != nil {
		// Shown but not focused: focus it, as VS Code does.
		a.focusTerminal()
		return
	}
	a.togglePanelVisibility()
}

func (a *app) togglePanelVisibility() {
	w := a.window
	w.PanelOpen = !w.PanelOpen
	if w.PanelOpen {
		if a.panelTerm == nil {
			a.newTerminal()
		}
		a.focusTerminal()
	} else {
		a.focusColumn()
	}
	a.settings.Changed()
}

// toggleTerminalLocation has new terminals open in the panel, or in the
// editor area again.
func (a *app) toggleTerminalLocation() {
	if a.settings.TerminalLocation == "" {
		a.settings.TerminalLocation = "editor"
	} else {
		a.settings.TerminalLocation = ""
	}
	a.settings.Changed()
}

// setPanelPosition moves the terminal panel to a side of the window, or
// back below the editors for "", and shows it when it was hidden.
func (a *app) setPanelPosition(pos string) {
	a.settings.PanelPosition = pos
	a.settings.Changed()
	if !a.window.PanelOpen {
		a.togglePanel()
	}
}

func shortenHome(p string) string {
	if remote.Is(p) {
		return remote.Display(p)
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		return shortenIn(p, home)
	}
	return p
}

// shortenIn is p with ~ for the home folder home when p is in it, or is
// it: of a folder, not of a name home only begins, and on Windows
// whatever the case of its letters, as C: and c: are one disk.
func shortenIn(p, home string) string {
	same := func(a, b string) bool { return a == b || hostOS == "windows" && strings.EqualFold(a, b) }
	home = strings.TrimSuffix(home, string(filepath.Separator))
	if home == "" || len(p) < len(home) || !same(p[:len(home)], home) {
		return p
	}
	if rest := p[len(home):]; rest == "" || strings.HasPrefix(rest, string(filepath.Separator)) {
		return "~" + rest
	}
	return p
}

func clamp(v, lo, hi float32) float32 { return max(lo, min(v, hi)) }
