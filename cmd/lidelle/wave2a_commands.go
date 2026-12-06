package main

import (
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

const (
	cmdSignatureHelp        = "editor.signatureHelp"
	cmdQuickFix             = "editor.quickFix"
	cmdRelatedFile          = "go.relatedFile"
	cmdAddCursorsToLineEnds = "sel.addCursorsToLineEnds"
	cmdEditorConfig         = "editor.editorConfig"
	cmdMinifyJSON           = "editor.minifyJSON"
)

// wave2aCommands supplies the IDs, labels and shortcuts for discovery.
func (a *app) wave2aCommands(t locales.Messages) []command {
	lineEnds := ""
	if macKeys() {
		lineEnds = "Shift+Alt+I"
	}
	return []command{
		{id: cmdSignatureHelp, label: t.Wave2A(locales.SignatureHelp), accel: "Ctrl+Shift+Space"},
		{id: cmdQuickFix, label: t.Wave2A(locales.QuickFix), accel: platformAccel(cmdQuickFix, "CmdOrCtrl+.")},
		{id: cmdRelatedFile, label: t.Wave2A(locales.RelatedFile), accel: platformAccel(cmdRelatedFile, "CmdOrCtrl+Alt+Shift+O")},
		{id: cmdAddCursorsToLineEnds, label: t.Wave2A(locales.AddCursorsToLineEnds), accel: lineEnds},
		{id: cmdMinifyJSON, label: t.Wave2A(locales.MinifyJSON)},
		{id: cmdEditorConfig, label: t.Wave2A(locales.EditorConfig)},
	}
}

// runWave2ACommand returns true for a command owned by this wave, even
// when its action is unavailable in where.
func (a *app) runWave2ACommand(id string, where keyPlace) bool {
	switch id {
	case cmdEditorConfig:
		if a.editorConfigAvailable() {
			a.toggleEditorConfig()
		} else {
			a.wave2aNotice(locales.EditorConfigUnavailable)
		}
	case cmdSignatureHelp, cmdQuickFix, cmdRelatedFile, cmdAddCursorsToLineEnds, cmdMinifyJSON:
		if where == placeEditor || where == placeCommand {
			a.runWave2AEditorCommand(id, a.activeEditor())
		}
	default:
		return false
	}
	return true
}

func (a *app) runWave2AEditorCommand(id string, d *editor) {
	switch id {
	case cmdSignatureHelp:
		a.showSignatureHelp(d)
	case cmdQuickFix:
		a.showQuickFix(d)
	case cmdRelatedFile:
		a.goToRelatedFile(d)
	case cmdAddCursorsToLineEnds:
		if a.lineEndCursorsAvailable(d) {
			a.queueEdit(d, a.addCursorsToLineEnds)
		} else {
			a.wave2aNotice(locales.LineEndCursorsUnavailable)
		}
	case cmdMinifyJSON:
		a.minifyJSON(d)
	}
}

// wave2aEditorKey handles the visible editor's shortcuts locally. Their
// alternate bindings use the regular keymap before this handler runs.
func (a *app) wave2aEditorKey(d *editor, ev ui.InputEvent) bool {
	if ev.Kind != ui.InputKeyDown || d.composing {
		return false
	}
	cmd := ui.Ctrl
	if macKeys() {
		cmd = ui.Super
	}
	var id string
	switch {
	case ev.Key == ui.KeySpace && ev.Mods == ui.Ctrl|ui.Shift:
		if !wave2aCodeEditor(d) {
			return false
		}
		id = cmdSignatureHelp
	case ev.Key == ui.KeyPeriod && ev.Mods == cmd:
		if !wave2aCodeEditor(d) || d.locked() {
			return false
		}
		id = cmdQuickFix
	case ev.Key == ui.KeyO && ev.Mods == cmd|ui.Alt|ui.Shift:
		if !relatedFileSupported(d.path) {
			return false
		}
		id = cmdRelatedFile
	case ev.Key == ui.KeyI && ev.Mods == ui.Alt|ui.Shift && macKeys():
		if !a.lineEndCursorsAvailable(d) {
			return false
		}
		id = cmdAddCursorsToLineEnds
	default:
		return false
	}
	if d != a.activeEditor() || !a.viewKeyEnabled(id, ev.Mods, ev.Key) {
		return false
	}
	// Option and AltGr shortcuts can still generate text after the keydown.
	// Hold these keys the way the keymap does until their keyup.
	if id == cmdAddCursorsToLineEnds || id == cmdRelatedFile && !macKeys() {
		key := ev.Key
		a.held = &key
		a.invalidate()
	}
	a.runWave2AEditorCommand(id, d)
	return true
}

func (a *app) wave2aNotice(key locales.Wave2AMessage, args ...any) {
	a.tell(note{message: locales.Wave2A(key, args...)})
	a.invalidate()
}

func (a *app) closeWave2AResources() {
	a.closeWave2ALSP()
	a.cancelRelatedFile()
}
