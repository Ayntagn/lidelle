package main

import "lidelle/locales"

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
	return []command{
		{id: cmdEditorConfig, label: t.Wave2A(locales.EditorConfig)},
	}
}

// runWave2ACommand returns true for a command owned by this wave, even
// when its action is unavailable in where.
func (a *app) runWave2ACommand(id string, _ keyPlace) bool {
	switch id {
	case cmdEditorConfig:
		if a.editorConfigAvailable() {
			a.toggleEditorConfig()
		} else {
			a.wave2aNotice(locales.EditorConfigUnavailable)
		}
	default:
		return false
	}
	return true
}

func (a *app) wave2aNotice(key locales.Wave2AMessage, args ...any) {
	a.tell(note{message: locales.Wave2A(key, args...)})
	a.invalidate()
}
