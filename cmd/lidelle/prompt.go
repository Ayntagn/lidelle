package main

import (
	"cmp"
	"slices"
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

// prompt asks for a name, as for a new file: done gets it, and returns
// why it cannot be taken, "" to close the prompt.
type prompt struct {
	title, hint string
	value       string
	err         string
	done        func(value string) string
	selected    bool
	// optional lets the value be empty.
	optional bool
	// valueLabel and descriptionLabel name the two fields of a prompt
	// that asks for more than a name, as a tag's name and description,
	// which it shows above them; descriptionLabel is "" for one field.
	valueLabel, descriptionLabel string
	description                  string
	// check labels a box under the fields, as whether to push what is
	// made, none for ""; options name the ways its action can go, the one
	// chosen as option, shown beside the box by name when there is one
	// and as a menu named optionLabel when there are several. checked is
	// whether the box is ticked, which done reads.
	check       string
	checked     bool
	options     []string
	option      string
	optionLabel string
	// cancel runs as the prompt closes without a value, when set.
	cancel func()
}

// cancelPrompt closes the prompt without a value.
func (a *app) cancelPrompt() {
	if pr := a.prompt; pr != nil {
		a.prompt = nil
		if pr.cancel != nil {
			pr.cancel()
		}
	}
}

// modalSheet places a modal under the title bar and routes its outside
// press and Escape through the same model action as the cancel button.
func (a *app) modalSheet(dismiss func() bool, build func(ui.Element)) {
	open := ui.NewSignal(true)
	ui.DialogBase(open, func(back, panel ui.Element) {
		back.Style(s.Justify(s.Start), s.Align(s.Center))
		build(a.floating(panel, true).Style(s.MaxWidth(s.Percent(92)), s.Margin(titleBarH+8, 0, 0, 0), s.Radius(10)))
	})
	ui.Watch(open.Get, func(shown, _ bool) {
		if !shown {
			if !dismiss() {
				open.Set(true)
			}
			a.changed()
		}
	})
}

func (a *app) promptView() {
	ui.DynamicOn(func() *prompt { a.uiChanges(); return a.prompt }, func(pr *prompt) {
		if pr != nil {
			a.promptSheet(pr)
		}
	})
}

func (a *app) promptSheet(pr *prompt) {
	p := a.pal
	value := ui.NewSignal(pr.value)
	description := ui.NewSignal(pr.description)
	checked := ui.NewSignal(pr.checked)
	option := ui.NewSignal(pr.option)
	problem := ui.NewSignal(pr.err)
	cancel := func() bool { a.cancelPrompt(); return true }
	disabled := func() bool { return !pr.optional && strings.TrimSpace(value.Get()) == "" }
	submit := func() {
		pr.value, pr.description, pr.checked, pr.option = value.Peek(), description.Peek(), checked.Peek(), option.Peek()
		pr.err = pr.done(pr.value)
		problem.Set(pr.err)
		if pr.err == "" && a.prompt == pr {
			a.prompt = nil
		}
		a.changed()
	}
	a.modalSheet(cancel, func(box ui.Element) {
		box.Style(s.Width(420), s.Padding(14, 16), s.Gap(10)).Label(pr.title).Children(func() {
			ui.Row().Style(s.Gap(8), s.Align(s.Center)).Children(func() {
				ui.Text(pr.title).Style(s.FontSize(13), s.FontWeight(600), s.TextColor(p.text), s.SingleLine(true), s.NoShrink(true))
				ui.Text(pr.hint).Style(s.FontSize(12), s.TextColor(p.faint), s.SingleLine(true), s.Shrink(1))
			})
			field := func(label string, input func()) {
				if label == "" {
					input()
					return
				}
				ui.Column().Style(s.Gap(4)).Children(func() {
					ui.Text(label).Style(s.FontSize(12), s.TextColor(p.muted))
					input()
				})
			}
			field(pr.valueLabel, func() {
				in := ui.TextInput(value).OnSubmit(submit).OnChange(func() {
					pr.value, pr.err = value.Peek(), ""
					problem.Set("")
				})
				a.textKeys(in.Element).Key("prompt-" + pr.title).AutoFocus().Style(s.FontSize(13)).
					Label(cmp.Or(pr.valueLabel, pr.title)).Error(problem)
				if !pr.selected {
					pr.selected = true
					in.SetTextSelection(0, stemLen(pr.value))
				}
				ui.Show(func() bool { return problem.Get() != "" }, func() {
					ui.Text(problem).Style(s.FontSize(12), s.TextColor(p.dangerFg))
				})
			})
			if pr.descriptionLabel != "" {
				field(pr.descriptionLabel, func() {
					desc := ui.TextInput(description).OnSubmit(submit)
					a.textKeys(desc.Element).Key("prompt-description").Style(s.FontSize(13)).Label(pr.descriptionLabel)
				})
			}
			if pr.check != "" {
				ui.Row().Style(s.Gap(6), s.Align(s.Center)).Children(func() {
					ui.Checkbox(checked, pr.check).Key("prompt-check")
					switch len(pr.options) {
					case 0:
					case 1:
						ui.Text(option).Style(s.FontSize(12.5), s.TextColor(p.text), s.SingleLine(true))
					default:
						ui.Select(option, pr.options).Key("prompt-option").Label(pr.optionLabel)
					}
				})
			}
			ui.Row().Style(s.Gap(8), s.Justify(s.End)).Children(func() {
				ui.Button(locales.ButtonCancel()).OnClick(func() { cancel(); a.changed() })
				ui.PrimaryButton(strings.TrimSuffix(pr.title, "…")).Disabled(disabled).OnClick(submit)
			})
		})
	})
}

// confirm asks whether to go on with something, as discarding changes:
// run runs once the button named ok is chosen, runAlternate once the
// one named alternate is. okShort and alternateShort name them when the
// window is too narrow for three buttons.
type confirm struct {
	title, message, ok string
	danger             bool
	run                func()
	alternate          string
	runAlternate       func()
	// cancel runs as the dialog is put off, by Cancel, Escape or a click
	// outside it.
	cancel         func()
	okShort        string
	alternateShort string
	// choices are the ways to go on that the dialog offers, choice the
	// one chosen, whose message it shows: a danger one makes the button
	// red.
	choices []confirmChoice
	choice  int
	// check labels a checkbox under the message, as "Don't ask again",
	// none for "", and checked is whether it is ticked, which run reads.
	check   string
	checked bool
}

// confirmChoice is a way to go on that a confirm offers.
type confirmChoice struct {
	label, message string
	danger         bool
}

// present shows a question the person asked for, as with a command: one
// shown already waits its turn again, first.
func (a *app) present(cf *confirm) {
	if a.confirm != nil {
		a.asks = slices.Insert(a.asks, 0, a.confirm)
	}
	a.confirm = cf
	a.invalidate()
}

// ask asks a question in the background, as a save's conflict: it waits
// for the box shown, if any, to close.
func (a *app) ask(cf *confirm) {
	a.asks = append(a.asks, cf)
	a.nextAsk()
}

// dismiss closes the question shown without going on, telling whoever
// asked.
func (a *app) dismiss() {
	cf := a.confirm
	a.confirm = nil
	if cf != nil && cf.cancel != nil {
		cf.cancel()
	}
	a.nextAsk()
}

// nextAsk shows the question waiting first once no box is shown.
func (a *app) nextAsk() {
	if len(a.asks) == 0 || a.overlaid() {
		return
	}
	a.confirm, a.asks = a.asks[0], a.asks[1:]
	a.invalidate()
}

// overlaid tells whether a box is shown over the window: a question, a
// prompt or a picker.
func (a *app) overlaid() bool {
	return a.confirm != nil || a.prompt != nil || a.signin != nil || a.diagram != nil ||
		a.quick.open || a.branches.open || a.stashes.open || a.prs.open || a.checks.open ||
		a.worktrees.open || a.repositories.picker.open || a.recents.open || a.pluginPick.open ||
		a.themes.open || a.remotePick.open || a.conflicts.open || a.wave2bModalOpen()
}

func (a *app) confirmView() {
	ui.Watch(a.uiChanges, func(_, _ uint64) { a.nextAsk() })
	ui.DynamicOn(func() *confirm { a.uiChanges(); return a.confirm }, func(cf *confirm) {
		if cf != nil {
			a.confirmSheet(cf)
		}
	})
}

func (a *app) confirmSheet(cf *confirm) {
	c, p := ui.Current(), a.pal
	width := float32(420)
	if cf.alternate != "" {
		width = 560
	}
	compact := func() bool { return cf.alternate != "" && c.Size().Get().Width < 560 }
	choice := ui.NewSignal(cf.choice)
	checked := ui.NewSignal(cf.checked)
	selected := func() confirmChoice {
		if len(cf.choices) == 0 {
			return confirmChoice{}
		}
		return cf.choices[clampInt(choice.Get(), 0, len(cf.choices)-1)]
	}
	dismiss := func() bool { a.dismiss(); return true }
	run := func(fn func()) {
		if a.confirm == cf {
			cf.choice, cf.checked = choice.Peek(), checked.Peek()
			a.confirm = nil
			fn()
			a.changed()
		}
	}
	a.modalSheet(dismiss, func(box ui.Element) {
		box.Style(s.Width(width), s.Padding(14, 16), s.Gap(10)).Label(cf.title).Children(func() {
			ui.Text(cf.title).Style(s.FontSize(13), s.FontWeight(600), s.TextColor(p.text))
			if cf.message != "" {
				ui.Text(cf.message).Style(s.FontSize(12.5), s.TextColor(p.muted), s.Overflow(s.ClipX))
			}
			if len(cf.choices) > 0 {
				labels := make([]string, len(cf.choices))
				for i, ch := range cf.choices {
					labels[i] = ch.label
				}
				ui.Segmented(choice, labels...).Key("confirm-choice").OnChange(func() { cf.choice = choice.Peek() })
				ui.Text(func() string { return selected().message }).Style(s.FontSize(12.5), s.Overflow(s.ClipX),
					s.TextColor(func() s.Color {
						if selected().danger {
							return p.dangerFg
						}
						return p.muted
					}),
				)
			}
			if cf.check != "" {
				ui.Checkbox(checked, cf.check).Key("confirm-check").OnShortcut(0, ui.KeyEnter, func() { run(cf.run) })
				ui.Watch(checked.Get, func(on, _ bool) { cf.checked = on })
			}
			ui.Row().Style(s.Gap(8), s.Justify(s.End)).Children(func() {
				padding := s.Dynamic(func() s.Attr {
					if compact() {
						return s.Of(s.FontSize(12), s.Padding(6, 8))
					}
					return s.Of()
				})
				ui.Button(locales.ButtonCancel()).Style(padding).OnClick(func() { dismiss(); a.changed() })
				if cf.alternate != "" {
					ui.Button(func() string {
						if compact() {
							return cmp.Or(cf.alternateShort, cf.alternate)
						}
						return cf.alternate
					}).Style(padding).OnClick(func() { run(cf.runAlternate) })
				}
				ok := ui.PrimaryButton(func() string {
					if compact() {
						return cmp.Or(cf.okShort, cf.ok)
					}
					return cf.ok
				}).AutoFocus().Style(padding, s.Dynamic(func() s.Attr {
					if cf.danger || selected().danger {
						return s.Of(s.Background(p.dangerFill), s.TextColor(p.dangerText),
							s.Hover(s.Background(p.dangerHover)), s.Pressed(s.Background(p.dangerPressed)),
						)
					}
					return s.Of()
				}))
				ok.OnClick(func() { run(cf.run) })
			})
		})
	})
}
