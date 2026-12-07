package main

import (
	"github.com/egoist/mygo"
	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/locales"
)

const (
	cmdQuickLook      = "explorer.quickLook"
	cmdScratchpad     = "file.scratchpad"
	cmdRunProjectTask = "go.runProjectTask"

	scratchpadAccel  = "Shift+Alt+CmdOrCtrl+N"
	projectTaskAccel = "Shift+CmdOrCtrl+B"
)

func wave2bText() locales.Wave2BMessages { return locales.In(i18n.Locale()).Wave2B() }

var wave2bDataDir = func() (string, error) { return mygo.App.Path(mygo.PathUserData) }

// wave2bCommands supplies the IDs, labels and shortcuts for discovery.
func (a *app) wave2bCommands(t locales.Messages) []command {
	text := t.Wave2B()
	cmds := []command{
		{id: cmdScratchpad, label: text.OpenScratchpad, accel: scratchpadAccel},
		{id: cmdRunProjectTask, label: text.RunTask, accel: projectTaskAccel},
	}
	if quickLookAvailable() {
		cmds = append(cmds, command{id: cmdQuickLook, label: text.QuickLook, accel: "Space"})
	}
	return cmds
}

// runWave2BCommand returns true for a command owned by this wave, even
// when its action is unavailable in where.
func (a *app) runWave2BCommand(id string, where keyPlace) bool {
	switch id {
	case cmdQuickLook:
		if quickLookAvailable() && (where == placeCommand || where == placeExplorer) {
			path := a.explorerChoice()
			if where == placeCommand && (a.window.SidebarClosed || a.window.SidebarView != "") {
				path = ""
			}
			a.quickLookSelection(path)
		}
	case cmdScratchpad:
		if wave2bWorkbench(where) {
			a.openScratchpad()
		}
	case cmdRunProjectTask:
		if wave2bWorkbench(where) {
			a.openProjectTasks()
		}
	default:
		return false
	}
	return true
}

func wave2bWorkbench(where keyPlace) bool {
	return where != placeInput && where != placeTerminal
}

func (a *app) quickLookSelection(path string) {
	text := wave2bText()
	switch {
	case a.treeRename != nil || path == "" || a.explorerMulti(path):
		a.tell(note{message: text.QuickLookSelect})
	case remote.Is(path):
		a.tell(note{message: text.QuickLookRemote})
	case a.explorerIsDir(path):
		a.tell(note{message: text.QuickLookFolder})
	default:
		a.openQuickLook(path)
	}
}

func (a *app) quickLookSpace(ev ui.InputEvent) bool {
	if !quickLookAvailable() || ev.Kind != ui.InputKeyDown || ev.Mods != 0 || ev.Key != ui.KeySpace ||
		a.treeRename != nil || !a.viewKeyEnabled(cmdQuickLook, 0, ui.KeySpace) {
		return false
	}
	path := a.explorerChoice()
	if path == "" || a.explorerMulti(path) || a.explorerIsDir(path) {
		return false
	}
	if !ev.Repeat {
		root := a.root
		a.post(func() {
			if !a.blurred && a.root == root && a.explorerChoice() == path {
				a.quickLookSelection(path)
			}
		})
	}
	return true
}

type wave2bState struct {
	scratchpad  *scratchpadOverlay
	probe       *taskProbe
	picker      int
	pickerEmpty string
}

// Only a project with a Wave 2B overlay or picker has an entry.
var wave2bStates map[*app]*wave2bState

func (a *app) startWave2BState() *wave2bState {
	if s := wave2bStates[a]; s != nil {
		return s
	}
	if wave2bStates == nil {
		wave2bStates = make(map[*app]*wave2bState)
	}
	s := &wave2bState{}
	wave2bStates[a] = s
	return s
}

func (a *app) releaseWave2BState() {
	if s := wave2bStates[a]; s != nil && s.scratchpad == nil && s.probe == nil && s.picker == 0 {
		delete(wave2bStates, a)
		if len(wave2bStates) == 0 {
			wave2bStates = nil
		}
	}
}

func (a *app) openWave2BPicker(items []pickItem, placeholder string, done func(int)) {
	s := a.startWave2BState()
	id := a.picksOpened + 1
	s.picker, s.pickerEmpty = id, ""
	a.openPluginPicker(items, placeholder, func(i int) {
		if s.picker == id {
			s.picker, s.pickerEmpty = 0, ""
			a.releaseWave2BState()
		}
		done(i)
	})
}

func (a *app) wave2bPickerEmpty() string {
	if s := wave2bStates[a]; s != nil {
		return s.pickerEmpty
	}
	return ""
}

func (a *app) wave2bPickerOpen() bool {
	s := wave2bStates[a]
	return s != nil && s.picker != 0 && a.pluginPick.open
}

func (a *app) wave2bModalOpen() bool {
	s := wave2bStates[a]
	return s != nil && (s.scratchpad != nil || s.probe != nil)
}

func (a *app) drawWave2BOverlay() {
	ui.DynamicOn(func() *scratchpadOverlay { a.uiChanges(); return a.scratchpad() }, func(s *scratchpadOverlay) {
		if s != nil {
			a.scratchpadView(s)
		}
	})
	cmd := ui.Ctrl
	if macKeys() {
		cmd = ui.Super
	}
	workbench := func() bool { return !a.overlaid() && wave2bWorkbench(a.keyFocus) && !a.terminalFocused() }
	scratchMods := cmd | ui.Shift | ui.Alt
	ui.Show(func() bool {
		a.uiChanges()
		return workbench() && a.viewKeyEnabled(cmdScratchpad, scratchMods, ui.KeyN)
	}, func() {
		ui.Shortcut(scratchMods, ui.KeyN, func() { a.openScratchpad(); a.changed() })
	})
	taskMods := cmd | ui.Shift
	ui.Show(func() bool {
		a.uiChanges()
		return workbench() && a.viewKeyEnabled(cmdRunProjectTask, taskMods, ui.KeyB)
	}, func() {
		ui.Shortcut(taskMods, ui.KeyB, func() { a.openProjectTasks(); a.changed() })
	})
}

// The close requests can be vetoed before any window is destroyed.
func flushWave2BDrafts(projects []*desktop) bool {
	for _, h := range projects {
		if !h.a.flushScratchpad() {
			h.show()
			return false
		}
	}
	return true
}

func (a *app) closeWave2BResources() {
	a.closeQuickLook()
	a.cancelTaskProbe()
	if a.wave2bPickerOpen() {
		a.closePluginPicker(-1)
	}
	a.closeScratchpad()
}

func (a *app) onProjectSwitchWave2B() { a.closeWave2BResources() }
