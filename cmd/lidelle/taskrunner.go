package main

import (
	"context"
	"fmt"
	"path/filepath"
	"slices"
	"strconv"
	"strings"

	"lidelle/internal/bg"
	"lidelle/internal/remote"
	"lidelle/internal/taskrunner"
)

type taskProbe struct {
	cancel context.CancelFunc
}

var discoverProjectTasks = taskrunner.Discover

func (a *app) openProjectTasks() {
	if a.loadsClosed {
		return
	}
	root := a.root
	if root == "" || remote.Is(root) {
		a.tell(note{message: wave2bText().TaskLocal})
		return
	}
	a.closeScratchpad()
	if a.scratchpad() != nil {
		return
	}
	a.cancelTaskProbe()
	if a.wave2bPickerOpen() {
		a.closePluginPicker(-1)
	}
	ctx, cancel := context.WithCancel(context.Background())
	probe := &taskProbe{cancel: cancel}
	a.startWave2BState().probe = probe
	text := wave2bText()
	var tasks []taskrunner.Task
	a.openWave2BPicker(nil, text.RunTask, func(i int) {
		if s := wave2bStates[a]; s != nil && s.probe == probe {
			a.cancelTaskProbe()
		}
		if i >= 0 && i < len(tasks) && a.root == root {
			a.runProjectTask(root, tasks[i], taskLabel(tasks[i].Argv))
		}
	})
	if ctx.Err() != nil {
		return
	}
	wave2bStates[a].pickerEmpty = text.TaskReading
	a.invalidate()
	discover := discoverProjectTasks
	bg.Go(func() {
		found, issues, err := discover(ctx, root)
		if ctx.Err() != nil {
			return
		}
		a.post(func() {
			if s := wave2bStates[a]; s == nil || s.probe != probe {
				return
			}
			a.cancelTaskProbe()
			if a.root == root && !a.loadsClosed {
				tasks = found
				a.showProjectTasks(root, found, issues, err)
			}
		})
	})
}

func (a *app) cancelTaskProbe() {
	if s := wave2bStates[a]; s != nil && s.probe != nil {
		s.probe.cancel()
		s.probe = nil
		a.releaseWave2BState()
	}
}

func (a *app) showProjectTasks(root string, tasks []taskrunner.Task, issues []taskrunner.Issue, readErr error) {
	text := wave2bText()
	s := wave2bStates[a]
	if readErr != nil {
		s.pickerEmpty = fmt.Sprintf(text.TaskReadFailed, firstLine(readErr.Error()))
		return
	}
	for _, issue := range issues {
		a.tell(note{message: fmt.Sprintf(text.TaskBadManifest, issue.Manifest, firstLine(issue.Err.Error()))})
	}
	if len(tasks) == 0 {
		s.pickerEmpty = text.TaskNone
		return
	}
	items := make([]pickItem, len(tasks))
	for i, task := range tasks {
		items[i] = pickItem{Label: taskLabel(task.Argv), Description: task.Manifest, Detail: root, Icon: "terminal"}
	}
	s.pickerEmpty = ""
	a.pluginPick.setItems(items)
}

func taskLabel(argv []string) string {
	args := slices.Clone(argv)
	for i, arg := range args {
		if strings.ContainsAny(arg, " \t\n\r\"';&|<>$") {
			args[i] = strconv.Quote(arg)
		}
	}
	return strings.Join(args, " ")
}

func (a *app) runProjectTask(root string, task taskrunner.Task, title string) {
	if a.loadsClosed || a.root != root {
		return
	}
	text := wave2bText()
	if task.Validate() != nil {
		a.tell(note{message: fmt.Sprintf(text.TaskChanged, task.Manifest)})
		return
	}
	tool := task.Argv[0]
	executable := tool
	if hostOS == "windows" {
		executable += ".exe"
	}
	path, err := lookPath(executable)
	if err != nil || !filepath.IsAbs(path) || hostOS == "windows" && !strings.EqualFold(filepath.Ext(path), ".exe") {
		msg := text.TaskMissingTool
		if hostOS == "windows" && task.Manifest == "package.json" {
			msg = text.TaskWindowsTool
		}
		a.tell(note{message: fmt.Sprintf(msg, tool)})
		return
	}
	argv := append([]string{path}, task.Argv[1:]...)
	a.openTaskTerminal(root, title, argv)
}
