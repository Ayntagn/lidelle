package main

import (
	"unicode/utf8"

	"github.com/egoist/mygo/plugins/terminal"

	"lidelle/locales"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"
)

// findTerminal is the terminal find is for: the one with the keyboard, of
// the panel or of a tab, nil for none.
func (a *app) findTerminal() *session {
	switch t := a.activeTab(); {
	case a.focus == paneTerminal:
		return a.panelTerm
	case a.focus == paneEditor && t != nil && t.term != nil:
		return t.term
	}
	return nil
}

// openTermFind opens the find bar of a terminal, its query selected so
// typing replaces it.
func (a *app) openTermFind(s *session) {
	s.findOpen = true
	if s.findEdit == nil || !s.findEdit.Valid() {
		s.findFocus = true
	} else {
		s.findEdit.Focus()
		s.findEdit.SetTextSelection(0, utf8.RuneCountInString(s.findQuery))
	}
	a.changed()
}

// termFindStep goes to the match of a terminal's search by after, opening
// its find bar: on toward older output, up the screen, as Return does in
// Ghostty's find, and back toward newer output.
func (a *app) termFindStep(s *session, by int) {
	if !s.findOpen {
		a.openTermFind(s)
	}
	if by > 0 {
		s.term.SearchNext()
	} else {
		s.term.SearchPrevious()
	}
}

// closeTermFind closes the find bar of a terminal, ends its search, and
// gives the keyboard back to the terminal.
func (a *app) closeTermFind(s *session) {
	s.findOpen = false
	s.term.EndSearch()
	s.focusView()
	a.changed()
}

// termFindView is the find bar of a terminal, over its top right. The
// terminal's search matches exactly but for the case of ASCII letters, so
// it has none of the editor's options.
func (a *app) termFindView(s *session) {
	c := ui.Current()
	ui.Show(func() bool { a.uiChanges(); return s.findOpen }, func() {
		// A terminal taking the place of one that ended searches again.
		ui.Watch(func() *terminal.Terminal { a.uiChanges(); return s.term }, func(t, _ *terminal.Terminal) {
			if t != nil && t.SearchStatus().Text != s.findQuery {
				t.Search(s.findQuery)
			}
		})
		count := func() (string, bool) {
			a.uiChanges()
			st := s.found
			switch {
			case s.findQuery == "", st.Text != s.findQuery, st.Searching:
				return "", false
			case st.Total > 0:
				return locales.FindCount(st.Selected, st.Total), false
			}
			return locales.FindNoResults(), true
		}
		box := a.floating(ui.Row().Key("term-find").Style(style.Position(style.Absolute), style.Top(4), style.Right(22), style.Width(330), style.Padding(5, 6), style.Gap(4), style.Align(style.Center), style.Radius(8)), false)
		box.Role(ui.RoleToolbar).Label(locales.FindLabel()).OnShortcut(0, ui.KeyEscape, func() { a.closeTermFind(s) })
		box.Children(func() {
			query := ui.NewSignal(s.findQuery)
			a.mediaField(func() bool { return s.findInput.Focused() }, 8).Children(func() {
				in := ui.TextInputBase(query).Placeholder(locales.FindLabel())
				s.findEdit = in
				a.textKeys(in.Element).Key("term-find-query").Ref(&s.findInput).Style(style.Grow(1), style.FontSize(12.5)).Label(locales.FindLabel())
				if s.findFocus {
					s.findFocus = false
					in.AutoFocus()
					in.SetTextSelection(0, utf8.RuneCountInString(s.findQuery))
				}
				ui.OnCleanup(func() {
					if s.findEdit == in {
						s.findEdit = nil
					}
				})
				in.OnChange(func() {
					s.findQuery = query.Peek()
					s.term.Search(s.findQuery)
					a.changed()
				}).OnTextKey(func(k ui.TextKey) bool {
					if k.Key != ui.KeyEnter {
						return false
					}
					if _, none := count(); none {
						shake(box, c.Now())
					}
					a.termFindStep(s, enterStepMods(k.Mods))
					return true
				})
			})
			ui.Text(func() string { label, _ := count(); return label }).Style(
				style.FontSize(findCountSize), style.FontFeatures("tnum"), style.Width(a.findCountWidth()), style.SingleLine(true), style.TextAlign(style.Center),
				style.TextColor(func() style.Color {
					if _, none := count(); none {
						return a.pal.dangerFg
					}
					return a.pal.muted
				}),
			)
			noMatches := func() bool { a.uiChanges(); return s.found.Total == 0 }
			a.iconButton(iconArrowUp(), locales.FindNextMatch(), false).Disabled(noMatches).OnClick(func() { a.termFindStep(s, 1) })
			a.iconButton(iconArrowDown(), locales.FindPrevMatch(keyText("Shift+Enter")), false).Disabled(noMatches).OnClick(func() { a.termFindStep(s, -1) })
			a.iconButton(iconX(), locales.CloseEsc(), false).OnClick(func() { a.closeTermFind(s) })
		})
	})
}
