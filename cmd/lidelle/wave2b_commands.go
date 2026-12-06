package main

import (
	"github.com/egoist/mygo/ui"

	"lidelle/locales"
)

const (
	cmdQuickLook      = "explorer.quickLook"
	cmdScratchpad     = "file.scratchpad"
	cmdRunProjectTask = "go.runProjectTask"
)

// wave2bCommands supplies the IDs, labels and shortcuts for discovery.
func (a *app) wave2bCommands(t locales.Messages) []command { return nil }

// runWave2BCommand returns true for a command owned by this wave, even
// when its action is unavailable in where.
func (a *app) runWave2BCommand(id string, where keyPlace) bool { return false }

func (a *app) drawWave2BOverlay(c *ui.Context) {}

func (a *app) closeWave2BResources() {}

func (a *app) onProjectSwitchWave2B() {}
