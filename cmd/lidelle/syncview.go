package main

import (
	"cmp"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/keymap"
	"lidelle/internal/settings"
	"lidelle/locales"
)

var (
	iconCloudCheck = lucide(`<path d="m17 15-5.5 5.5L9 18"/><path d="M5 17.743A7 7 0 1 1 15.71 10h1.79a4.5 4.5 0 0 1 1.5 8.742"/>`)
	iconCloudOff   = lucide(`<path d="m2 2 20 20"/><path d="M5.782 5.782A7 7 0 0 0 9 19h8.5a4.5 4.5 0 0 0 1.307-.193"/><path d="M21.532 16.5A4.5 4.5 0 0 0 17.5 10h-1.79A7.008 7.008 0 0 0 10 5.07"/>`)
	iconCloudAlert = lucide(`<path d="M12 12v4"/><path d="M12 20h.01"/><path d="M17 18h.5a1 1 0 0 0 0-9h-1.79A7 7 0 1 0 7 17.708"/>`)
	iconLogOut     = lucide(`<path d="m16 17 5-5-5-5"/><path d="M21 12H9"/><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/>`)
)

// syncStatusW is the width of settings sync's part of the status bar.
const syncStatusW = 2*6 + 12 + 2

// syncLook is how settings sync shows, as it is: its icon and color, a
// headline and a line under it.
type syncLook struct {
	icon            *ui.SVG
	color           style.Color
	title, subtitle string
}

func (a *app) syncLook(si syncInfo, now time.Time) syncLook {
	p := a.pal
	synced := locales.SyncNever()
	if !si.syncedAt.IsZero() {
		synced = locales.SyncSyncedAgo(ago(si.syncedAt, now))
	}
	switch {
	case si.busy:
		return syncLook{iconCloud(), p.accent, locales.SyncSyncing(), synced}
	case si.failure != "":
		sub := si.failure
		if !si.retryAt.IsZero() {
			sub = locales.SyncRetryIn(sub, countdown(si.retryAt.Sub(now)))
		}
		return syncLook{iconCloudOff(), p.danger, locales.SyncCouldNot(), sub}
	case si.conflict:
		return syncLook{iconCloudAlert(), p.modified, locales.SyncConflictTitle(), synced}
	case si.syncedAt.IsZero():
		return syncLook{iconCloud(), p.statusFg, locales.SyncNotYet(), synced}
	}
	return syncLook{iconCloudCheck(), p.added, locales.SyncUpToDateTitle(), synced}
}

// countdown is how long d is, as a clock counting down: "4:05".
func countdown(d time.Duration) string {
	s := max(int((d+time.Second-1)/time.Second), 0)
	return fmt.Sprintf("%d:%02d", s/60, s%60)
}

// countdownClock updates once per second while a mounted component has
// a deadline. Closing the component cancels its pending tick.
func countdownClock(deadline func() time.Time) func() time.Time {
	c := ui.Current()
	tick := ui.NewSignal(c.Now())
	ui.Watch(deadline, func(until, _ time.Time) {
		var cancel func()
		var update func()
		update = func() {
			now := c.Now()
			tick.Set(now)
			if now.Before(until) {
				delay := min(time.Second-now.Sub(now.Truncate(time.Second))+15*time.Millisecond, until.Sub(now))
				cancel = c.After(delay, update)
			}
		}
		update()
		ui.OnCleanup(func() {
			if cancel != nil {
				cancel()
			}
		})
	})
	return func() time.Time {
		tick.Get()
		return c.Now()
	}
}

// syncStatus is settings sync's part of the status bar, while signed in:
// a cloud that tells how the last sync went, and opens the account's
// panel.
func (a *app) syncStatus() {
	info := ui.NewMemo(func() syncInfo { a.uiChanges(); return a.host.syncInfo() })
	ui.Watch(info.Get, func(si, _ syncInfo) {
		if si.name == "" {
			a.syncOpen = false
		}
	})
	ui.Show(func() bool { return info.Get().name != "" }, func() {
		open := ui.NewSignal(a.syncOpen)
		ui.Watch(a.uiChanges, func(_, _ uint64) { open.Set(a.syncOpen) })
		ui.Watch(open.Get, func(shown, _ bool) { a.syncOpen = shown })
		button := ui.ButtonBase().Key("status:sync").Style(
			style.Height(statusBarH-6), style.Width(syncStatusW-2), style.Radius(4), style.Align(style.Center), style.Justify(style.Center), hoverFade,
			style.Dynamic(func() style.Attr { a.uiChanges(); return style.Hover(style.Background(a.pal.hover)) }),
			style.Dynamic(func() style.Attr {
				a.uiChanges()
				if open.Get() {
					return style.Background(a.pal.hover)
				}
				return style.Of()
			}),
		).Label(func() string { return locales.SyncPanelLabel(info.Get().name) }).Tooltip(func() string {
			if open.Get() {
				return ""
			}
			status := a.syncLook(info.Get(), time.Now())
			return status.title + " · " + status.subtitle
		}).OnClick(func() { open.Set(!open.Peek()) })
		button.Children(func() {
			ui.Show(func() bool { return info.Get().busy }, func() {
				ui.Spinner().Style(style.Width(11), style.Height(11))
			}, func() {
				ui.DynamicOn(func() *ui.SVG { return a.syncLook(info.Get(), time.Now()).icon }, func(icon *ui.SVG) {
					ui.Icon(icon).Style(style.FontSize(12.5), style.TextColor(func() style.Color {
						a.uiChanges()
						col := a.syncLook(info.Get(), time.Now()).color
						if col == a.pal.added {
							return a.pal.statusFg
						}
						return col
					}))
				})
			})
		})
		ui.PopoverBase(button, open, func(panel ui.Element) {
			a.syncPanel(panel, info.Get, func(fn func()) {
				open.Set(false)
				a.post(fn)
			})
		}, ui.Placement{Side: ui.SideTop, Align: style.End, Offset: 6})
	})
}

// syncPanel shows the account, sync status, preferences and account actions.
func (a *app) syncPanel(panel ui.Element, info func() syncInfo, close func(func())) {
	p := a.pal
	busy := func() bool { return info().busy }
	now := countdownClock(func() time.Time {
		si := info()
		if si.failure != "" && !si.busy {
			return si.retryAt
		}
		return time.Time{}
	})
	look := ui.NewMemo(func() syncLook {
		a.uiChanges()
		return a.syncLook(info(), now())
	})
	dropIn(a.floating(panel.Style(style.Width(304), style.Radius(10), style.Gap(0)), false), -4).
		Role(ui.RoleDialog).Label(func() string { return locales.SyncPanelLabel(info().name) })
	divider := func() { ui.Row().Style(style.Height(1), style.Background(p.border)) }
	panel.Children(func() {
		ui.Row().Style(style.Padding(14, 14, 12, 14), style.Gap(10), style.Align(style.Center)).Children(func() {
			ui.DynamicOn(func() string { return info().name }, func(name string) {
				ui.Avatar(name, a.host.syncPicture()).Style(style.FontSize(17), style.NoShrink(true))
			})
			ui.Column().Style(style.Gap(2), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
				ui.Text(func() string { return info().name }).Style(style.FontSize(13), style.FontWeight(600), style.TextColor(p.text), style.SingleLine(true))
				ui.Text(func() string { return cmp.Or(info().email, monHost()) }).Style(style.FontSize(11.5), style.TextColor(p.muted), style.SingleLine(true))
			})
		})
		divider()
		ui.Row().Style(style.Padding(10, 10, 10, 14), style.Gap(10), style.Align(style.Center)).Children(func() {
			ui.Row().Style(style.Width(28), style.Height(28), style.Radius(7), style.NoShrink(true), style.Align(style.Center), style.Justify(style.Center),
				style.Background(func() style.Color { return look.Get().color.Alpha(0.14) }),
			).Children(func() {
				ui.Show(busy, func() { ui.Spinner().Style(style.Width(13), style.Height(13)) }, func() {
					ui.DynamicOn(func() *ui.SVG { return look.Get().icon }, func(icon *ui.SVG) {
						ui.Icon(icon).Style(style.FontSize(15), style.TextColor(func() style.Color { return look.Get().color }))
					})
				})
			})
			ui.Column().Style(style.Gap(2), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
				ui.Text(func() string { return look.Get().title }).Style(style.FontSize(12.5), style.FontWeight(600), style.TextColor(p.text), style.SingleLine(true))
				ui.Text(func() string { return look.Get().subtitle }).Style(style.FontSize(11.5), style.TextColor(p.muted))
			})
			sync := ui.ButtonBase().Key("sync:now").Style(style.Width(28), style.Height(28), style.Radius(6), style.NoShrink(true), style.Align(style.Center), style.Justify(style.Center),
				style.Hover(style.Background(p.hover)), hoverFade,
			).Label(locales.CmdAccountSyncNow()).Tooltip(a.withKey(locales.CmdAccountSyncNow(), "account.syncNow")).Disabled(busy)
			pressPose(sync)
			sync.Children(func() {
				ui.Icon(iconRefresh()).Style(style.FontSize(14), style.TextColor(func() style.Color {
					if busy() {
						return p.faint
					}
					return p.muted
				}))
			}).OnClick(a.host.syncNow)
		})
		ui.Show(func() bool { return info().conflict }, func() {
			ui.Column().Style(style.Margin(0, 10, 10, 10), style.Padding(10, 12), style.Gap(8), style.Radius(8), style.Background(p.modified.Alpha(0.12)), style.BorderColor(p.modified.Alpha(0.30)), style.BorderWidth(1)).Children(func() {
				ui.Text(locales.SyncConflictMessage()).Style(style.FontSize(11.5), style.TextColor(p.text))
				ui.Row().Style(style.Gap(6), style.Justify(style.End)).Children(func() {
					ui.Button(locales.SyncKeepMine()).Style(style.FontSize(11.5), style.Padding(4, 10)).OnClick(func() { close(a.keepMyKeybindings) })
					ui.PrimaryButton(locales.SyncCompare()).Style(style.FontSize(11.5), style.Padding(4, 10)).OnClick(func() { close(a.compareKeybindings) })
				})
			})
		})
		divider()
		ui.Column().Style(style.Padding(10, 14, 6, 14), style.Gap(2)).Children(func() {
			ui.Text(strings.ToUpper(locales.SyncWhatSyncs())).Style(style.FontSize(10.5), style.FontWeight(600), style.LetterSpacing(0.7), style.TextColor(p.faint), style.Padding(0, 0, 4, 0))
			settingsOn := func() bool { a.uiChanges(); return !slices.Contains(a.settings.SyncIgnored, settings.SyncSettings) }
			keysOn := func() bool { a.uiChanges(); _, kept := a.settings.SyncKept(); return !kept }
			detail := func() string {
				a.uiChanges()
				keys, _ := a.settings.SyncKept()
				if n := len(keys); n > 0 && settingsOn() {
					return locales.SyncKeptHere(n)
				}
				return "settings.json"
			}
			a.syncRow("settings", iconSettings(), locales.SyncSettings(), detail, settingsOn, func(on bool) {
				a.settings.SyncIgnored = a.settings.SyncIgnoring(settings.SyncSettings, !on)
				a.settings.Changed()
			})
			a.syncRow("keybindings", iconKeyboard(), locales.SyncShortcuts(), func() string { return "keybindings.json" }, keysOn, func(on bool) {
				a.settings.SyncIgnored = a.settings.SyncIgnoring(settings.SyncKeybindings, !on)
				a.settings.Changed()
			})
			ui.ButtonBase().Key("sync:hint").Style(style.Padding(4, 0), style.Radius(4),
				style.TextColor(p.faint), style.Hover(style.TextColor(p.accent)),
			).Label(locales.SyncKeepHint()).OnClick(func() {
				close(func() { a.host.showSettings(settings.CatGeneral, "syncIgnored") })
			}).Children(func() { ui.Text(locales.SyncKeepHint()).Style(style.FontSize(11)) })
		})
		divider()
		ui.Row().Style(style.Padding(6, 6), style.Gap(2)).Children(func() {
			a.syncAction("manage", iconOpenFile(), locales.SyncManage(), func() { close(func() { a.services.OpenURL(monURL()) }) })
			ui.Spacer()
			a.syncAction("signout", iconLogOut(), locales.SyncSignOut(), func() { close(a.confirmSignOut) })
		})
	})
}

func (a *app) syncRow(key string, icon *ui.SVG, label string, detail func() string, on func() bool, toggle func(bool)) {
	p := a.pal
	value := ui.NewSignal(on())
	ui.Watch(on, func(now, _ bool) { value.Set(now) })
	set := func(now bool) { toggle(now); a.changed() }
	ui.ButtonBase().Key("sync:row:"+key).Style(style.Padding(5, 6), style.Margin(0, -6), style.Gap(10), style.Radius(6), style.Align(style.Center),
		style.Hover(style.Background(p.hover)), hoverFade,
	).Label(label).OnClick(func() { set(!value.Peek()) }).Children(func() {
		ui.Icon(icon).Style(style.FontSize(14), style.TextColor(p.muted), style.NoShrink(true))
		ui.Column().Style(style.Gap(1), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
			ui.Text(label).Style(style.FontSize(12.5), style.TextColor(p.text), style.SingleLine(true))
			ui.Text(detail).Style(style.FontSize(11), style.TextColor(p.faint), style.SingleLine(true))
		})
		ui.Switch(value, label).Key("sync:switch:" + key).OnChange(func() { set(value.Peek()) })
	})
}

func (a *app) syncAction(key string, icon *ui.SVG, label string, fn func()) {
	p := a.pal
	ui.ButtonBase().Key("sync:"+key).Style(style.Height(28), style.Padding(0, 8), style.Gap(6), style.Radius(6), style.Align(style.Center),
		style.TextColor(p.muted), style.Hover(style.Background(p.hover), style.TextColor(p.text)), hoverFade,
	).Label(label).OnClick(fn).Children(func() {
		ui.Icon(icon).Style(style.FontSize(13))
		ui.Text(label).Style(style.FontSize(12), style.SingleLine(true))
	})
}

// showSync opens the account's panel, or signs in to sync.
func (a *app) showSync() {
	if a.host.account() == "" {
		a.host.signIn()
		return
	}
	a.syncOpen = true
}

// confirmSignOut asks before signing out of settings sync.
func (a *app) confirmSignOut() {
	if a.host.account() == "" {
		return
	}
	a.present(&confirm{
		title: locales.SyncSignOutTitle(a.host.account()), message: locales.SyncSignOutMessage(),
		ok: locales.SyncSignOut(), run: func() { a.host.signOut() },
	})
}

// compareKeybindings shows this machine's keybindings.json and the one
// settings sync kept beside it, side by side, to merge by hand.
func (a *app) compareKeybindings() {
	path := keymap.Path(a.settings.Path())
	if path == "" {
		return
	}
	other := filepath.Join(filepath.Dir(path), conflictFile)
	if _, err := os.Stat(other); err != nil {
		a.tell(note{message: locales.SyncNoConflict()})
		a.host.syncConflictResolved()
		return
	}
	a.openKeybindings()
	col := a.column()
	var next *column
	if i := slices.Index(a.cols, col); i+1 < len(a.cols) {
		next = a.cols[i+1]
	} else {
		next = a.splitColumn(col, true)
	}
	a.openFileIn(next, next.active+1, other, true)
}

// keepMyKeybindings drops the account's keybindings.json that settings
// sync kept, keeping this machine's.
func (a *app) keepMyKeybindings() {
	path := keymap.Path(a.settings.Path())
	if path == "" {
		return
	}
	other := filepath.Join(filepath.Dir(path), conflictFile)
	if err := os.Remove(other); err != nil && !os.IsNotExist(err) {
		a.fail("%s", err.Error())
	}
	a.host.syncConflictResolved()
}

// signin is the dialog of a sign-in to settings sync: the code to approve
// on Mon, "" until Mon gives it, where to approve it and until when, and
// what cancels the sign-in.
type signin struct {
	code, url string
	expires   time.Time
	cancel    func()
}

func (a *app) signinView() {
	ui.DynamicOn(func() *signin { a.uiChanges(); return a.signin }, func(si *signin) {
		if si != nil {
			a.signinSheet(si)
		}
	})
}

func (a *app) signinSheet(si *signin) {
	p := a.pal
	cancel := func() {
		a.signin = nil
		si.cancel()
		a.changed()
	}
	now := countdownClock(func() time.Time { a.uiChanges(); return si.expires })
	ui.Overlay(func() {
		back := a.dialogBack()
		back.OverlayShortcut(0, ui.KeyEscape, cancel)
		back.Children(func() {
			a.floating(ui.Column().Style(style.Width(440), style.MaxWidth(style.Percent(92)), style.Margin(titleBarH+8, 0, 0, 0), style.Padding(20, 20, 16, 20), style.Gap(16), style.Radius(12)), true).
				Role(ui.RoleDialog).Label(locales.SyncSignInTitle()).Children(func() {
				ui.Row().Style(style.Gap(12), style.Align(style.Center)).Children(func() {
					ui.Row().Style(style.Width(40), style.Height(40), style.Radius(10), style.NoShrink(true), style.Align(style.Center), style.Justify(style.Center), style.Background(p.accent.Alpha(0.14))).Children(func() {
						ui.Icon(iconCloud()).Style(style.FontSize(20), style.TextColor(p.accent))
					})
					ui.Column().Style(style.Gap(3), style.Grow(1), style.Shrink(1), style.MinWidth(0)).Children(func() {
						ui.Text(locales.SyncSignInTitle()).Style(style.FontSize(15), style.FontWeight(600), style.TextColor(p.text))
						ui.Text(locales.SyncSignInLead()).Style(style.FontSize(12), style.TextColor(p.muted))
					})
				})
				ui.Column().Style(style.Padding(14, 16), style.Gap(12), style.Radius(10), style.Background(p.hover), style.BorderColor(p.border), style.BorderWidth(1)).Children(func() {
					ui.DynamicOn(func() string {
						a.uiChanges()
						if u, err := url.Parse(si.url); err == nil && u.Host != "" {
							return u.Host
						}
						return monHost()
					}, func(host string) { a.signinStep(1, locales.SyncStepSignIn(host)) })
					a.signinStep(2, locales.SyncStepCheck())
					ui.Row().Key("signin:code").Style(style.Justify(style.Center), style.Padding(2, 0, 4, 0), style.Gap(5), style.Align(style.Center), style.MinHeight(40)).Children(func() {
						ui.DynamicOn(func() string { a.uiChanges(); return si.code }, func(code string) {
							if code == "" {
								ui.Spinner().Style(style.Width(14), style.Height(14))
								ui.Text(locales.SyncGettingCode()).Style(style.FontSize(12), style.TextColor(p.muted))
							} else {
								a.codeTiles(code)
							}
						})
					})
					a.signinStep(3, locales.SyncStepApprove())
				})
				ui.Show(func() bool { a.uiChanges(); return si.code != "" }, func() {
					ui.Row().Style(style.Gap(8), style.Margin(-6, 0, 0, 2), style.Align(style.Center)).Children(func() {
						ui.Spinner().Style(style.Width(11), style.Height(11))
						ui.Text(func() string {
							a.uiChanges()
							if !si.expires.IsZero() {
								return locales.SyncWaitingExpires(countdown(si.expires.Sub(now())))
							}
							return locales.SyncWaiting()
						}).Style(style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1))
					})
				})
				ui.Row().Style(style.Gap(8), style.Justify(style.End), style.Align(style.Center)).Children(func() {
					ui.Button(locales.ButtonCancel()).OnClick(cancel)
					ui.Button(locales.SyncCopyCode()).Disabled(func() bool { a.uiChanges(); return si.code == "" }).OnClick(func() {
						a.services.Clipboard().SetText(si.code)
						a.tell(note{message: locales.SyncCodeCopied()})
					})
					ui.PrimaryButton(locales.SyncOpenBrowser()).Disabled(func() bool { a.uiChanges(); return si.url == "" }).AutoFocus().OnClick(func() {
						a.services.OpenURL(si.url)
					})
				})
			})
		})
	})
}

// signinStep is a numbered step of the sign-in.
func (a *app) signinStep(n int, text string) {
	p := a.pal
	ui.Row().Style(style.Gap(10), style.Align(style.Center)).Children(func() {
		ui.Row().Style(style.Width(20), style.Height(20), style.Radius(10), style.NoShrink(true), style.Align(style.Center), style.Justify(style.Center), style.Background(p.accent.Alpha(0.16))).Children(func() {
			ui.Text(fmt.Sprint(n)).Style(style.FontSize(11), style.FontWeight(600), style.TextColor(p.accent))
		})
		ui.Text(text).Style(style.FontSize(12.5), style.TextColor(p.text), style.Grow(1), style.Shrink(1))
	})
}

// codeTiles shows a sign-in code a character to a tile, as "ABCD-EFGH",
// which one can select and copy whole.
func (a *app) codeTiles(code string) {
	p := a.pal
	for i, r := range code {
		if r == '-' {
			ui.Row().Key(i).Style(style.Width(10), style.Height(2), style.Radius(1), style.Background(p.faint), style.Margin(0, 3))
			continue
		}
		ui.Row().Key(i).Style(style.Width(30), style.Height(38), style.Radius(7), style.Align(style.Center), style.Justify(style.Center), style.Background(style.Palette.
			Surface), style.BorderColor(p.border), style.BorderWidth(1, 1, 1, 1)).Children(func() {
			ui.Text(string(r)).Style(style.Font(a.font.family), style.FontSize(19), style.FontWeight(600), style.TextColor(p.text))
		})
	}
}
