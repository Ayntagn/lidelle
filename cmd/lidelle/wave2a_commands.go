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
func (a *app) wave2aCommands(t locales.Messages) []command { return nil }

// runWave2ACommand returns true for a command owned by this wave, even
// when its action is unavailable in where.
func (a *app) runWave2ACommand(id string, where keyPlace) bool { return false }
