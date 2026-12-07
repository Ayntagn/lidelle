package main

import (
	"cmp"
	"fmt"
	"strconv"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

// mergeViewUI shows the three-way merge of a conflicted file: the two
// sides read only beside the result, which the user edits, with the
// conflicts marked in all three, the actions of the one chosen above
// them, and the file's resolution at the end.
func (a *app) mergeViewUI(v *mergeView) {
	v.ensurePaneScroll()
	a.refreshMerge(v)
	ui.Watch(a.uiChanges, func(_, _ uint64) { a.refreshMerge(v) })
	type mergePage struct {
		doc    *document
		err    string
		binary bool
	}
	ui.DynamicOn(func() mergePage {
		a.uiChanges()
		var doc *document
		if v.loaded && !v.loading {
			doc = v.doc
		}
		return mergePage{doc, v.err, v.binary}
	}, func(page mergePage) {
		p := a.pal
		message := page.err
		if page.binary {
			message = locales.MergeBinary()
		}
		if message != "" || page.doc == nil {
			ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill), style.Background(p.editor),
				style.Align(style.Center), style.Justify(style.Center)).Children(func() {
				if message != "" {
					ui.Text(message).Style(style.FontSize(13), style.TextColor(p.muted))
				}
			})
			return
		}
		type mergeUpdate struct {
			rev, edit  uint64
			y0, y1, y2 float32
			focused    bool
		}
		update := ui.OnFrame(func(ui.Frame) bool {
			if page.doc.buf.Version() != v.gen {
				v.syncRegions()
			}
			if d := v.ed; d != nil {
				if !a.prefs().Vim {
					vimReset(d)
				}
				if v.panes[1].area.Focused() {
					v.doc.typist = d
				}
				d.observe()
				if len(d.cmds) > 0 {
					cmds := d.cmds
					d.cmds = nil
					for _, cmd := range cmds {
						cmd(d)
					}
					a.invalidate()
				}
				if d.focusNext && d.area.Valid() {
					d.focusNext = false
					d.area.Focus(ui.FocusOptions{PreventScroll: true})
				}
			}
			a.syncMergePanes(v)
			return false
		})
		ui.Watch(func() mergeUpdate {
			return mergeUpdate{a.uiChanges(), page.doc.buf.Edits(), v.panes[0].scroll.Y(), v.panes[1].scroll.Y(), v.panes[2].scroll.Y(), v.panes[1].area.Focused()}
		}, func(_, _ mergeUpdate) { update.Start() })
		body := ui.Column().Style(style.Width(style.Fill), style.Height(style.Fill),
			style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }))
		size := body.Size()
		body.Children(func() {
			ui.Dynamic(func() { a.uiChanges(); a.mergeHead(v, size.Get().Width) })
			ui.Dynamic(func() { a.uiChanges(); a.mergeActions(v, size.Get().Width) })
			ui.Row().Style(style.Grow(1), style.MinHeight(0), style.Align(style.Stretch)).Children(func() {
				layout := ui.NewSignal(uint64(0))
				a.mergePane(v, 0, v.oursLabel(), v.oursTip(), layout)
				ui.Dynamic(func() { a.uiChanges(); layout.Get(); a.mergeGutter(v, 0) })
				a.mergePane(v, 1, v.resultLabel(), v.resultTip(), layout)
				ui.Dynamic(func() { a.uiChanges(); layout.Get(); a.mergeGutter(v, 1) })
				a.mergePane(v, 2, v.theirsLabel(), v.theirsTip(), layout)
			})
		})
	})
}

// mergeHead is the bar over the panes: the file in conflict, how many of
// its conflicts stand, how many of the files of the merge stand resolved,
// and what ends them, over a line that fills as the conflicts resolve.
// As the window narrows, the file actions go one by one into the
// overflow menu, the least needed first, each only once the row would
// not hold it, as the status bar's parts go.
func (a *app) mergeHead(v *mergeView, width float32) {
	c := ui.Current()
	p := a.pal
	resolved := a.mergeResolved(v)
	filesResolved, filesTotal := a.mergeResolvedCount()
	if v.files != nil {
		filesResolved, filesTotal = 0, 0 // the files of a tool, not of the repository's conflicts
	}
	measure := func(s string, size float32) float32 {
		w, _ := measureEditorText(c.Theme(), 0, ui.Span{Text: s, Style: style.FontSize(size)})
		return w
	}
	// The file actions of the row: on the bar while it fits, in the
	// overflow menu once it does not. Rank is the order they go in; the
	// counts go before them and only hide, the menu holds no word.
	button := func(label string) float32 { return mergeTextButtonW(label) }
	var acts []*mergeAction
	add := func(rank int, label, tip string, w float32, act func(), menu bool) {
		acts = append(acts, &mergeAction{rank: rank, label: label, tip: tip, w: w, act: act, menu: menu, onBar: true})
	}
	if n := len(v.regions); n > 0 {
		pill := locales.MergeConflictsCount(strconv.Itoa(v.unresolved()), strconv.Itoa(n))
		add(-2, pill, "", measure(pill, 10.5)+2*7, nil, false)
	}
	if filesTotal > 1 {
		count := locales.MergeFilesResolved(filesTotal, strconv.Itoa(filesResolved))
		add(-1, count, "", measure(count, 11.5), nil, false)
	}
	if filesTotal > 0 {
		tip := locales.MergeConflictsTip(cmp.Or(v.op.Title(), locales.MergeOpMerge()))
		add(0, locales.MergeConflictsEllipsis(), tip, button(locales.MergeConflictsEllipsis()), a.openConflicts, true)
		add(1, locales.MergeSaveClose(), locales.MergeSaveCloseTip(), button(locales.MergeSaveClose()),
			func() { a.post(func() { a.saveCloseMerge(v) }) }, true)
	}
	if !resolved && filesTotal > 1 {
		add(2, locales.MergeApplyChanges(), locales.MergeApplyChangesTip(), button(locales.MergeApplyChanges()),
			func() { a.post(func() { a.applyMergeChanges(v) }) }, true)
	}
	add(3, locales.ButtonSave(), locales.MergeSaveTip(), button(locales.ButtonSave()),
		func() { a.post(func() { a.saveMerge(v) }) }, true)
	if !resolved {
		add(4, locales.MergeResetBase(), locales.MergeResetBaseTip(), button(locales.MergeResetBase())+12+5,
			func() { a.post(func() { a.resetMerge(v) }) }, true)
		add(5, locales.MergeMarkResolved(), locales.MergeMarkResolvedTip(), measure(locales.MergeMarkResolved(), 13)+2*14+8,
			func() { a.post(func() { a.completeMerge(v) }) }, true)
	}
	head := ui.Column().Key("merge-head").Style(style.Background(p.chrome))
	head.Children(func() {
		row := ui.Row().Key("merge-head-row").Style(style.Height(34), style.Padding(0, 10, 0, 10), style.Gap(8), style.Align(style.Center))
		// What the row holds besides them: its padding, the icon, the
		// name, and the divider between Apply and the rest. The tip's
		// gaps and the name's weight the measures miss go in too.
		used := 2*10 + 22 + measure(v.name(), 13) + 6 + 3*8 + 2*8 + 4
		if !resolved {
			used += 21
		}
		any := mergeDrop(acts, used, width, 8)
		onBar := func(rank int) *mergeAction { return mergeOnBar(acts, rank) }
		pillAct, countAct := onBar(-2), onBar(-1)
		row.Children(func() {
			ui.Box().Style(style.Width(22), style.Height(22)).Style(style.Radius(6), style.NoShrink(true), style.Background(p.changed.Alpha(0.14)), style.Justify(style.Center), style.Align(style.Center)).Children(func() {
				ui.Icon(iconMerge()).Style(style.FontSize(13), style.TextColor(p.changed))
			})
			ui.Text(v.name()).Style(style.FontSize(13), style.FontWeight(600), style.TextColor(p.text), style.SingleLine(true), style.NoShrink(true))
			tip := locales.MergeConflictTip()
			if op := v.op.Title(); op != "" {
				tip = locales.MergeOpStoppedFile(op)
			}
			ui.Text(tip).Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true), style.Shrink(1))
			if pillAct != nil {
				col := p.text
				pillBox := ui.Box().Key("merge-count").Style(style.Height(18), style.Padding(0, 7), style.Radius(9), style.NoShrink(true), style.Align(style.Center), style.Justify(style.Center)).
					Label(locales.MergeConflictsUnresolved()).Tooltip(locales.MergeConflictsUnresolvedTip())
				if v.unresolved() > 0 {
					pillBox.Style(style.Background(p.danger.Alpha(0.16)))
					col = p.dangerFg
				} else {
					pillBox.Style(style.Background(p.added.Alpha(0.16)))
					col = p.addedFg
				}
				pillBox.Style(hoverFade)
				pillBox.Children(func() {
					ui.RichText(func() {
						ui.Text(pillAct.label).Style(style.FontSize(10.5), style.FontWeight(650), style.TextColor(col))
					}).Style(style.SingleLine(true))
				})
			}
			if countAct != nil {
				ui.Text(countAct.label).
					Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true), style.NoShrink(true)).
					Tooltip(locales.MergeFilesResolvedTip(cmp.Or(v.op.Title(), locales.MergeOpMerge())))
			}
			ui.Spacer()
			if !resolved && !v.binary && v.loaded {
				b := a.mergeButtonBase("merge-apply", locales.MergeApply(), locales.MergeApplyTip())
				b.Menu(func(m *ui.Menu) {
					m.Item(locales.MergeApplyAll()).OnClick(func() {
						a.post(func() { a.applyNonConflicts(v, applyAll) })
					})
					m.Item(locales.MergeApplyLeft()).OnClick(func() {
						a.post(func() { a.applyNonConflicts(v, applyLeft) })
					})
					m.Item(locales.MergeApplyRight()).OnClick(func() {
						a.post(func() { a.applyNonConflicts(v, applyRight) })
					})
					m.Item(locales.MergeApplyAuto()).Checked(a.prefs().MergeAutoApply).OnClick(func() {
						a.post(func() { a.setMergeAutoApply(!a.prefs().MergeAutoApply) })
					})
					m.Separator()
					m.Item(locales.MergeResolveSimple()).Disabled(v.unresolved() == 0).OnClick(func() {
						a.post(func() { a.resolveSimpleConflicts(v) })
					})
					m.Submenu(locales.MergeCompareContents(), func(m *ui.Menu) {
						base, ours, theirs, result := locales.MergeBaseName(), locales.MergeOursName(), locales.MergeTheirsName(), locales.MergeResultName()
						for _, pair := range []struct{ left, right, l, r string }{
							{"base", "ours", base, ours}, {"base", "theirs", base, theirs},
							{"ours", "theirs", ours, theirs}, {"base", "result", base, result},
						} {
							m.Item(locales.MergeCompareWith(pair.l, pair.r)).OnClick(func() {
								a.post(func() { a.compareMergeContents(v, pair.left, pair.right) })
							})
						}
					})
				})
				col := p.text
				b.Children(func() {
					ui.Icon(iconChevronsRight()).Style(style.FontSize(12), style.TextColor(p.muted))
					ui.Text(locales.MergeApply()).Style(style.FontSize(11.5), style.FontWeight(500), style.TextColor(col), style.SingleLine(true))
					ui.Icon(iconChevronDown()).Style(style.FontSize(11), style.TextColor(p.muted))
				})
			}
			if !resolved {
				if ac := onBar(4); ac != nil {
					a.mergeIconButton("merge-reset", iconUndo(), ac.label, ac.tip).OnClick(func() {
						ac.act()
					})
				}
			}
			// The divider stands while a button it separates does.
			if !resolved && (onBar(3) != nil || onBar(2) != nil || onBar(1) != nil || onBar(0) != nil || onBar(5) != nil) {
				mergeDivider(p)
			}
			if ac := onBar(3); ac != nil {
				a.mergeButton("merge-save", ac.label, ac.tip).OnClick(func() {
					ac.act()
				})
			}
			if ac := onBar(2); ac != nil {
				a.mergeButton("merge-apply-next", ac.label, ac.tip).OnClick(func() {
					ac.act()
				})
			}
			if ac := onBar(1); ac != nil {
				a.mergeButton("merge-save-close", ac.label, ac.tip).OnClick(func() {
					ac.act()
				})
			}
			if ac := onBar(0); ac != nil {
				a.mergeButton("merge-files", ac.label, ac.tip).OnClick(func() {
					ac.act()
				})
			}
			if ac := onBar(5); ac != nil {
				b := ui.PrimaryButton(ac.label).Key("merge-resolved").Style(style.Height(24))
				b.Tooltip(ac.tip)
				pressPose(b)
				b.OnClick(func() {
					ac.act()
				})
			}
			if any {
				a.mergeMore("merge-more", acts)
			}
		})
		// How far the conflicts are resolved, filling as they are.
		done := float32(1)
		if n := len(v.regions); n > 0 && !resolved {
			done = float32(n-v.unresolved()) / float32(n)
		}
		col := p.accent
		if done >= 1 {
			col = p.added
		}
		ui.Box().Style(style.Height(2), style.Background(p.border.Alpha(0.6))).Children(func() {
			ui.Box().Style(style.Height(2), style.Width(style.Percent(done*100)), style.Background(col),
				ui.Animate(&ui.Transition{Animation: motionAnimation(motionMove), Size: true, Colors: true}))
		})
	})
}

// mergeActions is the bar of the conflict chosen, or of the file once it
// stands resolved. Its actions go into its overflow menu one by one as
// the window narrows, as the head's do.
func (a *app) mergeActions(v *mergeView, width float32) {
	p := a.pal
	resolved := a.mergeResolved(v)
	row := ui.Row().Key("merge-actions-row").Style(style.Height(30), style.Padding(0, 10, 0, 6), style.Gap(6), style.Align(style.Center), style.Background(p.chrome))
	button := func(label string) float32 { return mergeTextButtonW(label) }
	var acts []*mergeAction
	add := func(rank int, label, tip string, act func()) {
		acts = append(acts, &mergeAction{rank: rank, label: label, tip: tip, w: button(label), act: act, menu: true, onBar: true})
	}
	if resolved {
		if v.op != "" {
			add(2, locales.MergeContinueOp(v.op.Title()), locales.MergeContinueOpTip(v.op.Title()), func() { a.post(a.continueOp) })
		}
		add(1, locales.MergeRestoreConflict(), locales.MergeRestoreConflictTip(), func() { a.post(func() { a.restoreMerge(v) }) })
		add(0, locales.OpenFile(), locales.MergeOpenFileTip(), func() { a.post(func() { a.openPath(v.path, true) }) })
	} else if i := v.chosen; i >= 0 && i < len(v.regions) {
		// The bluntest go first: the whole-file sides, then the sides of
		// the conflict, the right before the left, keeping to the left.
		add(0, locales.MergeUseRight(), locales.MergeUseRightTip(), func() { a.post(func() { a.resolveUsingMerge(v, false) }) })
		add(1, locales.MergeUseLeft(), locales.MergeUseLeftTip(), func() { a.post(func() { a.resolveUsingMerge(v, true) }) })
		add(2, locales.MergeIgnoreRight(), locales.MergeIgnoreRightTip(), func() {
			a.post(func() { a.dropMergeSide(v, i, false); a.flashMergeRegion(v, i) })
		})
		add(3, locales.MergeIgnoreLeft(), locales.MergeIgnoreLeftTip(), func() {
			a.post(func() { a.dropMergeSide(v, i, true); a.flashMergeRegion(v, i) })
		})
		add(4, locales.DiffAcceptRight(), locales.MergeAcceptRightTip(), func() {
			a.post(func() { a.takeMergeSide(v, i, false); a.flashMergeRegion(v, i) })
		})
		add(5, locales.DiffAcceptLeft(), locales.MergeAcceptLeftTip(), func() {
			a.post(func() { a.takeMergeSide(v, i, true); a.flashMergeRegion(v, i) })
		})
	}
	// What the row holds besides the actions: its padding, the gaps, and
	// then the arrows of the conflicts and the state's dot, or the check
	// of a file resolved. The dividers come with their sides below.
	used := float32(2*10 + 6*6 + 6 + 6)
	if resolved {
		used += 13
	} else {
		used += 2*26 + 7
		if v.chosen >= 0 && v.chosen < len(v.regions) {
			used += 2 * 17 // the dividers between the groups
		}
	}
	any := mergeDrop(acts, used, width, 6)
	row.Children(func() {
		if resolved {
			ui.Icon(iconCheck()).Style(style.FontSize(13), style.TextColor(p.added), style.NoShrink(true))
			done := locales.MergeFileResolved()
			if op := v.op.Title(); op != "" {
				done = locales.MergeFileResolvedOp(op)
			}
			ui.Text(done).Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true), style.Shrink(1))
			ui.Spacer()
			if ac := mergeOnBar(acts, 2); ac != nil {
				a.mergeButton("merge-continue", ac.label, ac.tip).OnClick(func() {
					ac.act()
				})
			}
			if ac := mergeOnBar(acts, 1); ac != nil {
				a.mergeButton("merge-restore", ac.label, ac.tip).OnClick(func() {
					ac.act()
				})
			}
			if ac := mergeOnBar(acts, 0); ac != nil {
				a.mergeButton("merge-open", ac.label, ac.tip).OnClick(func() {
					ac.act()
				})
			}
			if any {
				a.mergeMore("merge-actions-more", acts)
			}
			return
		}
		a.iconButton(iconArrowUp(), locales.MergePrevConflict(), false).OnClick(func() {
			a.post(func() { a.stepMergeRegion(v, -1) })
		})
		a.iconButton(iconArrowDown(), locales.MergeNextConflict(), false).OnClick(func() {
			a.post(func() { a.stepMergeRegion(v, 1) })
		})
		i := v.chosen
		if i < 0 || i >= len(v.regions) {
			ui.Text(locales.MergeConflictsToResolve(len(v.regions))).Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true))
			ui.Spacer()
			return
		}
		r := v.regions[i]
		st := v.stateOf(r)
		state := map[regionState]string{
			regionUndecided: locales.MergeStateBase(),
			regionLeft:      locales.MergeStateOurs(),
			regionRight:     locales.MergeStateTheirs(),
			regionBoth:      locales.MergeStateBoth(),
			regionEdited:    locales.MergeStateEdited(),
			regionIgnored:   locales.MergeStateIgnored(),
		}[st]
		dot := p.added
		switch st {
		case regionUndecided:
			dot = p.danger
		case regionEdited:
			dot = p.changed
		}
		ui.Box().Key("merge-state-dot").Style(style.Width(7), style.Height(7)).Style(style.Radius(3.5), style.NoShrink(true), style.Background(dot)).Style(hoverFade)
		ui.Text(locales.MergeConflictOf(strconv.Itoa(i+1), strconv.Itoa(len(v.regions)), state)).
			Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true), style.Shrink(1))
		ui.Spacer()
		if ac := mergeOnBar(acts, 5); ac != nil {
			a.mergeIconButton("merge-accept-l", iconChevronsRight(), ac.label, ac.tip).OnClick(func() {
				ac.act()
			})
		}
		if ac := mergeOnBar(acts, 3); ac != nil {
			a.mergeIconButton("merge-ignore-l", iconX(), ac.label, ac.tip).OnClick(func() {
				ac.act()
			})
		}
		// The dividers stand while a button of each side they separate
		// does: the conflict's left, its right, the whole file's sides.
		if mergeOnBar(acts, 5) != nil || mergeOnBar(acts, 3) != nil {
			if mergeOnBar(acts, 2) != nil || mergeOnBar(acts, 4) != nil {
				mergeDivider(p)
			}
		}
		if ac := mergeOnBar(acts, 2); ac != nil {
			a.mergeIconButton("merge-ignore-r", iconX(), ac.label, ac.tip).OnClick(func() {
				ac.act()
			})
		}
		if ac := mergeOnBar(acts, 4); ac != nil {
			a.mergeIconButton("merge-accept-r", iconChevronsLeft(), ac.label, ac.tip).OnClick(func() {
				ac.act()
			})
		}
		if mergeOnBar(acts, 5) != nil || mergeOnBar(acts, 3) != nil || mergeOnBar(acts, 2) != nil || mergeOnBar(acts, 4) != nil {
			if mergeOnBar(acts, 1) != nil || mergeOnBar(acts, 0) != nil {
				mergeDivider(p)
			}
		}
		if ac := mergeOnBar(acts, 1); ac != nil {
			a.mergeButton("merge-use-l", ac.label, ac.tip).OnClick(func() {
				ac.act()
			})
		}
		if ac := mergeOnBar(acts, 0); ac != nil {
			a.mergeButton("merge-use-r", ac.label, ac.tip).OnClick(func() {
				ac.act()
			})
		}
		if any {
			a.mergeMore("merge-actions-more", acts)
		}
	})
}

// mergeDivider is a short line between the groups of buttons of a merge's
// bars.
func mergeDivider(p *palette) {
	ui.Box().Style(style.Width(1), style.Height(14)).Style(style.NoShrink(true), style.Margin(0, 2, 0, 2), style.Background(p.border))
}

// mergeAction is an action of a merge bar: on its row while it fits, in
// the row's overflow menu once it does not. Rank is the order they go in,
// the least needed first; menu says the overflow holds it. The words of
// the head, which only hide, have none.
type mergeAction struct {
	rank  int
	label string
	tip   string
	w     float32
	act   func()
	menu  bool
	onBar bool
}

// mergeTextButtonW is the width of a merge bar's button of a label: the text,
// its padding and border, and a little the measure misses.
func mergeTextButtonW(label string) float32 {
	c := ui.Current()
	w, _ := measureEditorText(c.Theme(), 0, ui.Span{Text: label, Style: style.FontSize(11.5)})
	return w + 2*8 + 2 + 8
}

// mergeDrop marks the actions of a merge bar as its row drops them, the
// least needed first, each only once the row would not hold it, and says
// whether one went to the overflow. Used is what the row holds besides
// the actions, width the room it has, gap the room after every child.
func mergeDrop(acts []*mergeAction, used, width, gap float32) bool {
	const overflow = float32(12 + 2*8 + 2 + 4)
	for _, ac := range acts {
		used += ac.w + gap
	}
	any := false
	for _, ac := range acts {
		if used <= width {
			break
		}
		ac.onBar = false
		used -= ac.w + gap
		if ac.menu && !any {
			any = true
			used += overflow + gap
		}
	}
	return any
}

// mergeOnBar returns the action of a rank while it stands on the row.
func mergeOnBar(acts []*mergeAction, rank int) *mergeAction {
	for _, ac := range acts {
		if ac.rank == rank && ac.onBar {
			return ac
		}
	}
	return nil
}

// mergeMore is the ⋯ button of a merge bar's row, holding the actions
// that went from it, in the row's order.
func (a *app) mergeMore(key string, acts []*mergeAction) {
	p := a.pal
	b := a.mergeButtonBase(key, locales.MergeMoreActions(), locales.MergeMoreActions())
	b.Menu(func(m *ui.Menu) {
		for _, ac := range acts {
			if ac.onBar || !ac.menu {
				continue
			}
			m.Item(ac.label).OnClick(func() {
				ac.act()
			})
		}
	})
	b.Children(func() {
		ui.Icon(iconMore()).Style(style.FontSize(12), style.TextColor(p.muted))
	})
}

// mergeButtonBase is a small button of the merge's bars, outlined, its
// face filling under the pointer, to put its content in.
func (a *app) mergeButtonBase(key, label, tip string) ui.Element {
	p := a.pal
	b := ui.ButtonBase().Key(key).Style(style.Height(22), style.Padding(0, 8), style.Gap(5), style.Radius(5), style.Align(style.Center), style.NoShrink(true), style.BorderWidth(1), style.BorderColor(p.border)).Label(label).Tooltip(tip)
	b.Style(style.Hover(style.Background(p.hover.Over(p.chrome))))
	b.Style(hoverFade)
	pressPose(b)
	return b
}

// mergeButton is a small button of the merge's bars, and reports whether
// it was clicked.
func (a *app) mergeButton(key, label, tip string) ui.Element {
	p := a.pal
	b := a.mergeButtonBase(key, label, tip)
	b.Children(func() {
		ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(500), style.TextColor(p.text), style.SingleLine(true))
	})
	return b
}

// mergeIconButton is mergeButton with an icon before its label.
func (a *app) mergeIconButton(key string, icon *ui.SVG, label, tip string) ui.Element {
	p := a.pal
	b := a.mergeButtonBase(key, label, tip)
	b.Children(func() {
		ui.Icon(icon).Style(style.FontSize(12), style.TextColor(p.muted), style.GroupHover(style.TextColor(p.text)))
		ui.Text(label).Style(style.FontSize(11.5), style.FontWeight(500), style.TextColor(p.text), style.SingleLine(true))
	})
	return b
}

// mergePane is one of the three panes of a merge: its label over a pane
// that scrolls its text both ways, the conflicts marked in it. Pane 1,
// the result, is the one edited.
func (a *app) mergePane(v *mergeView, k int, label, tip string, layout *ui.Signal[uint64]) {
	buf := v.paneBuf(k)
	if buf == nil {
		return
	}
	pane := &v.panes[k]
	ui.Column().Key(fmt.Sprintf("merge-pane-%d", k)).Style(style.Grow(1), style.Width(0), style.MinWidth(0)).Children(func() {
		ui.Row().Key(fmt.Sprintf("merge-head-%d", k)).Style(style.Height(20), style.Padding(0, 8, 0, diffRailW+8),
			style.Align(style.Center), style.Background(func() style.Color { a.uiChanges(); return a.pal.chrome })).Label(label).Tooltip(tip).Children(func() {
			ui.Text(label).Style(style.FontSize(10.5), style.FontWeight(600), style.LetterSpacing(0.4),
				style.TextColor(func() style.Color { a.uiChanges(); return a.pal.muted }), style.SingleLine(true), style.Shrink(1))
		})
		horizontal := ui.ScrollView().Key(fmt.Sprintf("merge-scroll-%d", k)).Ref(&pane.horizontal).TrackScroll(pane.hscroll).
			Style(style.Direction(style.Horizontal), style.Overflow(style.ScrollX), style.Width(style.Fill),
				style.Grow(1), style.MinHeight(0), style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }))
		size := horizontal.Size()
		horizontal.Children(func() {
			width := ui.NewSignal(style.Fill)
			area := ui.TextAreaBufferBase(buf).ReadOnly(func() bool {
				a.uiChanges()
				return k != 1 || a.prefs().Vim && v.ed.vim.mode != vimInsert || a.chording() || v.ed.locked()
			})
			area.Ref(&pane.area).Label(label).Tooltip(tip).TrackScroll(pane.scroll).Style(style.Width(width), style.Height(style.Fill),
				style.Dynamic(func() style.Attr {
					a.uiChanges()
					f := a.font
					return style.Of(editorFontStyle(f.font()), style.FixedLineHeight(f.lineH), style.TextColor(a.pal.text),
						style.TabSize(float32(f.tabSize)), style.Padding(editorPadY, textPadR, editorPadY, mergeTextX),
						style.SelectionColor(a.pal.selected), style.NoWrap(!a.wrapsMerge(v)))
				})).OnScroll(func(ev ui.ScrollEvent) bool {
				if max(ev.DX, -ev.DX) <= max(ev.DY, -ev.DY) {
					return false
				}
				pane.hscroll.ScrollTo(clamp(pane.hscroll.X()+ev.DX, 0, pane.hscroll.MaxX()), 0)
				return true
			}).Draw(func(pt *ui.Painter, r ui.Rect) { a.paintMergeRegions(pt, v, k, r) })
			wrapped := area.TrackLines()
			type measureKey struct {
				version uint64
				font    codeFont
				width   float32
				wrap    bool
			}
			var measuring measureKey
			var waitLayout bool
			measure := ui.OnFrame(func(ui.Frame) bool {
				if !measuring.wrap || !area.Valid() || measuring.width <= 0 {
					return false
				}
				if waitLayout {
					waitLayout = false
					return true
				}
				pane.lines = wrapped.Peek()
				a.layOutMergeLines(v, k, measuring.version, measuring.width)
				area.Repaint()
				if !pane.sweeping {
					a.invalidate()
				}
				return pane.sweeping
			})
			measure.Stop()
			if k == 1 {
				d := v.ed
				d.area, d.scrollEl = area.Element, horizontal
				d.hscroll, d.vscroll = pane.hscroll, pane.scroll
				d.textX, d.gutterW = mergeTextX, diffRailW
				if d.focusNext {
					area.AutoFocus(ui.FocusOptions{PreventScroll: true})
				}
				a.takeKeys(area.Element, placeEditor, func(ev ui.InputEvent) bool {
					taken := a.editorKey(d, ev)
					if taken {
						a.invalidate()
					}
					return taken
				})
			} else {
				a.takeKeys(area.Element, placeDiff, func(ev ui.InputEvent) bool {
					taken := a.mergePaneKey(v, k, ev)
					if taken {
						a.invalidate()
					}
					return taken
				})
			}
			area.OnPointer(func(ev ui.PointerEvent) {
				if ev.Kind == ui.PointerPress && ev.Button == 0 {
					a.chooseMergeLine(v, k, ev.Y)
					a.invalidate()
				}
			})
			type paneUpdate struct {
				revision, ver uint64
				size          ui.Size
				lines         ui.TextLines
				x, maxX, y    float32
			}
			ui.Watch(func() paneUpdate {
				return paneUpdate{a.uiChanges(), buf.Edits(), size.Get(), wrapped.Get(),
					pane.hscroll.X(), pane.hscroll.MaxX(), pane.scroll.Y()}
			}, func(now, _ paneUpdate) {
				if !area.Valid() {
					return
				}
				pane.lines = now.lines
				pane.viewH = now.size.Height
				v.viewW, v.viewH = now.size.Width, now.size.Height
				contentW := now.size.Width
				wrap := a.wrapsMerge(v)
				if wrap {
					if pane.hscroll.X() != 0 {
						pane.hscroll.ScrollTo(0, 0)
					}
				} else {
					if pane.wideVer != buf.Version()+1 {
						pane.wideVer = buf.Version() + 1
						pane.widest = widestOf(v.paneLines(k))
					}
					contentW = max(contentW, textXOf(a.font, pane.widest))
				}
				if contentW > 0 {
					width.Set(style.Px(contentW))
				} else {
					width.Set(style.Fill)
				}
				if k == 1 {
					v.ed.lastView = horizontal.Bounds()
					v.ed.lines.native = now.lines
					a.mergeResultSync(v, area, buf.Version())
					if v.ed.focusNext {
						v.ed.focusNext = false
						area.Focus(ui.FocusOptions{PreventScroll: true})
					}
				}
				next := measureKey{now.ver, a.font, contentW, wrap}
				if next != measuring {
					measuring, waitLayout = next, true
					pane.laidW, pane.sweeping = -1, wrap && contentW > 0
					measure.Start()
				}
				layout.Set(layout.Peek() + 1)
				area.ScrollbarInsets(style.Pad(2, max(0, now.maxX-now.x)+2, 2, 0))
				area.Repaint()
			})
		})
	})
}

// mergeResultSync gives the result's text area the editor's selection,
// and the editor the one the area has, as the editor view does.
func (a *app) mergeResultSync(v *mergeView, area *ui.TextAreaElement, ver uint64) {
	if v == nil || v.ed == nil {
		return
	}
	edited := ver != v.ed.version
	v.ed.version = ver
	if r := v.ed.pending; r != nil {
		area.SetTextSelection(r[0], r[1])
		v.ed.pending, v.ed.resync, v.ed.parked = nil, false, -1
	}
	if v.ed.resync || !v.ed.caretSeen {
		v.ed.resync = false
		area.SetTextSelection(v.ed.sel[0], v.ed.sel[1])
	}
	anchor, caret := textAreaAnchorCaret(area, v.ed.sel)
	if sel := [2]int{anchor, caret}; sel != v.ed.sel {
		if !edited {
			v.ed.hist.typing = false // the caret moved: typing after starts a step
		}
		v.ed.sel = sel
	}
	// The area has the selection now, whatever it reads as: a caret that
	// equals the one kept must not keep the merge re-pushing it, for the
	// push reveals the caret and the pane would snap back to it forever.
	v.ed.caretSeen = true
}

// mergePaneKey takes the keys of a read-only pane of a merge: scrolling,
// and going from conflict to conflict.
func (a *app) mergePaneKey(v *mergeView, pane int, ev ui.InputEvent) bool {
	if ev.Kind == ui.InputPointerDown && ev.Button == 0 {
		a.chooseMergeLine(v, pane, ev.Y)
		return false
	}
	if ev.Kind != ui.InputKeyDown || ev.Mods&^ui.Shift != 0 {
		return false
	}
	lineH := a.font.lineH
	page := max(v.panes[pane].viewH-lineH, lineH)
	g := a.mergeGeometry(v, pane)
	scroll := func(dy float32) {
		s := v.panes[pane].scroll
		end := max(0, 2*editorPadY+g.top(v.paneLineCount(pane))-v.panes[pane].viewH)
		s.ScrollTo(s.X(), clamp(s.Y()+dy, 0, end))
	}
	switch ev.Key {
	case ui.KeyJ, ui.KeyDown:
		scroll(lineH)
	case ui.KeyK, ui.KeyUp:
		scroll(-lineH)
	case ui.KeyF, ui.KeyPageDown:
		scroll(page)
	case ui.KeyB, ui.KeyPageUp:
		scroll(-page)
	case ui.KeyG:
		if ev.Mods&ui.Shift != 0 {
			scroll(1e9)
		} else {
			scroll(-1e9)
		}
	case ui.KeyBracketRight:
		a.stepMergeRegion(v, 1)
	case ui.KeyBracketLeft:
		a.stepMergeRegion(v, -1)
	default:
		return false
	}
	return true
}

// paintMergeRegions paints the conflicts of a pane: a tint over the
// lines each has there, the deeper for the one chosen, and a rail of the
// state by them.
func (a *app) paintMergeRegions(pt *ui.Painter, v *mergeView, k int, r ui.Rect) {
	p := a.pal
	if a.wrapsMerge(v) {
		// In Draw the pane's area stands laid out: its lines can be laid
		// out for their height, rather than estimated.
		a.layOutMergeLines(v, k, v.paneBuf(k).Version(), r.W)
		if v.panes[k].sweeping {
			pt.RepaintNext() // the next band, though nothing else moves
		}
	} else {
		// Unwrapped, the area drops the wrapped heights: wrapping again
		// lays them out anew.
		v.panes[k].laidW = 0
	}
	g := a.mergeGeometry(v, k)
	sc := v.panes[k].scroll.Y()
	first := max(g.at(sc-editorPadY)-1, 0)
	last := g.at(sc+v.panes[k].viewH) + 2
	if !v.panes[k].sweeping {
		// A sweeping frame reads estimates: its range says nothing about
		// where the view is.
		v.panes[k].viewFirst, v.panes[k].viewLast = first, last
	}
	// The changes of a side's own that are no conflict, which the result
	// lacks.
	if k != 1 {
		for _, b := range a.mergeBands(v, k) {
			lo, hi := b.h.A, b.h.A+b.h.ALen
			if b.region >= 0 || !b.own || hi <= first || lo >= last {
				continue
			}
			y := r.Y + editorPadY + g.top(lo) - sc
			h := max(g.top(hi)-g.top(lo), 2)
			if hi == lo {
				y--
			}
			pt.Fill(ui.Rect{X: r.X, Y: y, W: r.W, H: h}, p.changed.Alpha(0.09), 0)
			pt.Fill(ui.Rect{X: r.X, Y: y, W: diffRailW, H: h}, p.changed.Alpha(0.6), 0)
		}
	}
	for i, reg := range v.regions {
		lo, hi := v.regionLines(reg, k)
		if lo < 0 || hi <= first || lo >= last {
			continue
		}
		if hi == lo {
			hi = lo + 1 // an insertion shows a row of its own
		}
		col := p.added
		switch st := v.stateOf(reg); {
		case st == regionUndecided:
			col = p.danger
		case st == regionEdited:
			col = p.changed
		case st == regionIgnored, st == regionLeft && k == 2, st == regionRight && k == 0:
			col = p.muted // the side the conflict did not take
		}
		y := r.Y + editorPadY + g.top(lo) - sc
		h := g.top(hi) - g.top(lo)
		bg := col.Alpha(0.09)
		if i == v.chosen {
			bg = col.Alpha(0.20)
		}
		pt.Fill(ui.Rect{X: r.X, Y: y, W: r.W, H: h}, bg, 0)
		rail := col.Alpha(0.5)
		if i == v.chosen {
			rail = col
		}
		pt.Fill(ui.Rect{X: r.X, Y: y, W: diffRailW, H: h}, rail, 0)
	}
	if k == 1 {
		a.paintMergeFlash(pt, v, r)
	}
}

// paneBuf returns the text buffer a pane shows.
func (v *mergeView) paneBuf(k int) *ui.TextBuffer {
	switch k {
	case 0:
		return v.oursBuf
	case 2:
		return v.theirsBuf
	}
	if v.doc != nil {
		return v.doc.buf
	}
	return nil
}

// paneLines returns the lines a pane shows.
func (v *mergeView) paneLines(k int) []string {
	switch k {
	case 0:
		return v.oursLines
	case 2:
		return v.theirsLines
	}
	if v.doc != nil {
		return v.resultLines()
	}
	return nil
}

// paneLineCount returns how many lines a pane has.
func (v *mergeView) paneLineCount(k int) int {
	return len(v.paneLines(k))
}

// widestOf returns the longest line of lines, in columns.
func widestOf(lines []string) int {
	widest := 0
	for _, l := range lines {
		if n := columns(clipLine(l)); n > widest {
			widest = n
		}
	}
	return widest
}

// textXOf is where a pane's text starts, past the rail and the padding,
// and how wide its content is for its longest line.
func textXOf(f codeFont, widest int) float32 {
	return mergeTextX + textPadR + float32(widest)*f.charW
}

// mergeGeometry places the lines of pane k of a merge in its content: a
// row of its own each as the lines do not wrap, or where the pane laid
// them out as they do — an editor's geometry over the pane's lines.
func (a *app) mergeGeometry(v *mergeView, k int) geometry {
	g := geometry{lineH: a.font.lineH, n: v.paneLineCount(k)}
	if a.wrapsMerge(v) {
		g.lines = &v.panes[k].lines
	}
	return g
}

// mergeLayOutMax is how many lines of a wrapping merge pane are laid out
// for their height at once: every line of the files a merge stops for, or
// the first ones of a giant one.
const mergeLayOutMax = 8192

// mergeLayOutStep is how many lines of a wrapping merge pane a frame
// lays out beyond those in view, until every line stands measured.
const mergeLayOutStep = 768

// layOutMergeLines lays out the lines of pane k as it wraps, once for
// its text and the width it has. A pane is narrow, so its lines wrap
// deep; the heights the area has not measured it estimates, and a scroll
// into estimated country — as revealing a conflict goes — lands the view
// where its heights say there is text that is not, and the pane shows a
// blank. The lines in view are laid out at once; the rest follow a band
// a frame, so that dragging the window or the sidebar lays out the view
// of the frame, not every line of a giant file three times over.
func (a *app) layOutMergeLines(v *mergeView, k int, ver uint64, w float32) {
	p := &v.panes[k]
	n := min(p.lines.Count(), mergeLayOutMax)
	if p.laidVer == ver && p.laidW == w && p.laidFont == a.font && p.laidFrom == 0 && p.laidTo >= n {
		return
	}
	if p.laidVer != ver || p.laidW != w || p.laidFont != a.font {
		// A new text or a new width: the lines in view first, the rest a
		// band a frame, sweeping outward until all stand measured. While
		// the width keeps changing the far lines wait, so a drag does
		// not reshape thousands of them a frame. The window is the view
		// as the last frame drew it, by line: the heights of this frame
		// are estimates until the area lays the new width out, and
		// reading them here would place the window by a guess.
		p.laidVer, p.laidW, p.laidFont = ver, w, a.font
		slack := int(v.panes[k].viewH/a.font.lineH) + 48
		p.laidFrom = max(p.viewFirst-slack, 0)
		p.laidTo = min(p.viewLast+slack, n)
		if p.viewLast <= p.viewFirst {
			p.laidFrom, p.laidTo = 0, min(slack, n) // no frame has drawn: the head of the file
		}
		for i := p.laidFrom; i < p.laidTo; i++ {
			p.lines.Rows(i)
		}
		p.sweeping = p.laidFrom > 0 || p.laidTo < n
		return
	}
	if !p.sweeping {
		return
	}
	// The width stands: sweep outward a band a frame.
	from := max(p.laidFrom-mergeLayOutStep, 0)
	to := min(p.laidTo+mergeLayOutStep, n)
	for i := from; i < p.laidFrom; i++ {
		p.lines.Rows(i)
	}
	for i := p.laidTo; i < to; i++ {
		p.lines.Rows(i)
	}
	p.laidFrom, p.laidTo = from, to
	p.sweeping = p.laidFrom > 0 || p.laidTo < n
}
