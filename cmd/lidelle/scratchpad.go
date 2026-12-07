package main

import (
	"errors"
	"fmt"
	"path/filepath"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/fileio"
	"lidelle/internal/scratchpad"
	"lidelle/locales"
)

type scratchpadOverlay struct {
	store       *scratchpad.Store
	text, saved string
	failure     string
}

func (a *app) scratchpad() *scratchpadOverlay {
	if s := wave2bStates[a]; s != nil {
		return s.scratchpad
	}
	return nil
}

func (a *app) openScratchpad() {
	if a.loadsClosed || a.scratchpad() != nil {
		return
	}
	dir, err := wave2bDataDir()
	if err == nil {
		var store *scratchpad.Store
		var body string
		store, body, err = scratchpad.Open(filepath.Join(dir, "scratchpad.txt"))
		if err == nil {
			a.cancelTaskProbe()
			if a.wave2bPickerOpen() {
				a.closePluginPicker(-1)
			}
			a.startWave2BState().scratchpad = &scratchpadOverlay{store: store, text: body, saved: body}
			a.invalidate()
			return
		}
	}
	a.tell(note{message: scratchpadFailure(err, false)})
}

func scratchpadFailure(err error, saving bool) string {
	text := wave2bText()
	switch {
	case errors.Is(err, scratchpad.ErrOpen):
		return text.ScratchpadOpenElsewhere
	case errors.Is(err, fileio.ErrTooLarge):
		return text.ScratchpadTooLarge
	case errors.Is(err, scratchpad.ErrNotText):
		return text.ScratchpadNotText
	case saving && errors.Is(err, fileio.ErrChanged):
		return text.ScratchpadChanged
	case saving:
		return fmt.Sprintf(text.ScratchpadSaveFailed, firstLine(err.Error()))
	default:
		return fmt.Sprintf(text.ScratchpadReadFailed, firstLine(err.Error()))
	}
}

func (a *app) flushScratchpad() bool {
	s := a.scratchpad()
	if s == nil || s.text == s.saved {
		return true
	}
	if err := s.store.Save(s.text); err != nil {
		s.failure = scratchpadFailure(err, true)
		a.invalidate()
		return false
	}
	s.saved, s.failure = s.text, ""
	a.invalidate()
	return true
}

func (a *app) closeScratchpad() {
	if a.scratchpad() != nil && a.flushScratchpad() {
		a.releaseScratchpad()
	}
}

func (a *app) releaseScratchpad() {
	s := wave2bStates[a]
	s.scratchpad.store.Close()
	*s.scratchpad = scratchpadOverlay{}
	s.scratchpad = nil
	a.releaseWave2BState()
	a.invalidate()
}

func (a *app) scratchpadView(s *scratchpadOverlay) {
	text, p := wave2bText(), a.pal
	value := ui.NewSignal(s.text)
	ui.Watch(value.Get, func(value, _ string) { s.text = value })
	save := func() { a.flushScratchpad(); a.changed() }
	close := func() bool {
		a.closeScratchpad()
		return a.scratchpad() != s
	}
	a.modalSheet(close, func(box ui.Element) {
		box.Style(style.Width(640), style.MaxHeight(style.Percent(82)), style.Padding(14, 16), style.Gap(10)).Label(text.Scratchpad)
		box.OnShortcut(ui.Cmd, ui.KeyS, save)
		box.Children(func() {
			ui.Text(text.Scratchpad).Style(style.FontSize(14), style.FontWeight(600), style.TextColor(p.text))
			draft := ui.TextArea(value)
			a.textKeys(draft.Element).Key("scratchpad-text").AutoFocus().
				Style(style.Height(320), style.MinHeight(70), style.Shrink(1), style.FontSize(14)).Label(text.Scratchpad)
			failed := func() bool { a.uiChanges(); return s.failure != "" }
			ui.Show(failed, func() {
				ui.Text(func() string { a.uiChanges(); return s.failure }).Style(style.FontSize(12), style.TextColor(p.dangerFg))
			})
			ui.Row().Style(style.Gap(8), style.Justify(style.End)).Children(func() {
				ui.Show(failed, func() {
					ui.Button(locales.ButtonDiscard()).OnClick(func() {
						a.present(&confirm{title: text.ScratchpadDiscard, ok: locales.ButtonDiscard(), danger: true,
							run: func() {
								if a.scratchpad() == s {
									a.releaseScratchpad()
								}
							}})
					})
				})
				ui.Button(text.ScratchpadClose).OnClick(func() { close(); a.changed() })
				ui.PrimaryButton(locales.ButtonSave()).Disabled(func() bool { a.uiChanges(); return value.Get() == s.saved }).OnClick(save)
			})
		})
	})
}
