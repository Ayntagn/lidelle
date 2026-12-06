package main

import (
	"errors"
	"fmt"
	"path/filepath"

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

func (a *app) scratchpadView(c *ui.Context, s *scratchpadOverlay) {
	text, p := wave2bText(), a.pal
	ui.Overlay(c, func() {
		back := a.dialogBack(c.Key("scratchpad"))
		back.Children(func() {
			box := a.floating(c, ui.Column(c).Width(640).MaxWidthPercent(92).MaxHeightPercent(82).
				Margin(titleBarH+8, 0, 0, 0).Padding(14, 16).Gap(10).Radius(10), true).
				Role(ui.RoleDialog).Label(text.Scratchpad)
			box.Children(func() {
				ui.Text(c, text.Scratchpad).FontSize(14).FontWeight(600).TextColor(p.text)
				a.textKeys(ui.TextArea(c.Key("scratchpad-text"), &s.text)).AutoFocus().
					Height(320).MinHeight(70).Shrink(1).FontSize(14).Label(text.Scratchpad)
				if s.failure != "" {
					ui.Text(c, s.failure).FontSize(12).TextColor(p.dangerFg)
				}
				ui.Row(c).Gap(8).Justify(ui.End).Children(func() {
					if s.failure != "" && ui.Button(c, locales.ButtonDiscard()).Clicked() {
						a.present(&confirm{title: text.ScratchpadDiscard, ok: locales.ButtonDiscard(), danger: true,
							run: func() {
								if a.scratchpad() == s {
									a.releaseScratchpad()
								}
							}})
					}
					if ui.Button(c, text.ScratchpadClose).Clicked() {
						a.closeScratchpad()
					}
					if ui.PrimaryButton(c, locales.ButtonSave()).Disabled(s.text == s.saved).Clicked() {
						a.flushScratchpad()
					}
				})
			})
			if back.OverlayShortcut(ui.Cmd, ui.KeyS) {
				a.flushScratchpad()
			}
			if back.OverlayShortcut(0, ui.KeyEscape) || box.PressedOutside() {
				a.closeScratchpad()
			}
		})
	})
}
