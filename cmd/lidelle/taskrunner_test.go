package main

import (
	"context"
	"errors"
	"fmt"
	"lidelle/internal/termstatus"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/egoist/mygo/plugins/terminal"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/settings"
	"lidelle/internal/taskrunner"
	"lidelle/locales"
)

func TestProjectTaskShortcutLaunchesSelectedArgvOnce(t *testing.T) {
	hs := newHarness(t, false)
	a := hs.a
	t.Cleanup(a.closeWave2BResources)
	root := filepath.Join(t.TempDir(), "project & space")
	writeWave2BFile(t, filepath.Join(root, "go.mod"), "module fixture\n")
	manifest := filepath.Join(root, "package.json")
	writeWave2BFile(t, manifest, `{"scripts":{"check name; echo":"script"}}`)
	a.openFolder(root)
	hs.settle()
	originalLookup, originalNew := lookPath, newTaskTerminal
	t.Cleanup(func() { lookPath, newTaskTerminal = originalLookup, originalNew })
	tool := "npm"
	if hostOS == "windows" {
		tool += ".exe"
	}
	executable := filepath.Join(t.TempDir(), "tool path", tool)
	lookPath = func(name string) (string, error) {
		if name == tool {
			return executable, nil
		}
		return originalLookup(name)
	}
	var options []terminal.Options
	newTaskTerminal = func(opts terminal.Options, _ *termstatus.Observer) (*terminal.Terminal, error) {
		options = append(options, opts)
		return nil, errors.New("test launcher")
	}
	hs.key(ui.Cmd|ui.Shift, ui.KeyB)
	hs.until("project task picker", func() bool { return len(a.pluginPick.items) > 0 })
	if len(options) != 0 || len(a.pluginPick.items) != 3 {
		t.Fatalf("before selecting: launched %d, items = %+v", len(options), a.pluginPick.items)
	}
	item := a.pluginPick.items[0]
	if item.Description != "package.json" || item.Detail != root || item.Label != `npm run "check name; echo"` {
		t.Fatalf("project task row = %+v", item)
	}
	hs.key(0, ui.KeyEnter)
	a.closePluginPicker(0)
	if len(options) != 1 || options[0].Dir != root ||
		!slices.Equal(options[0].Command, []string{executable, "run", "check name; echo"}) {
		t.Fatalf("launch options = %+v", options)
	}
	if a.pluginPick.items != nil || a.pluginPick.done != nil || wave2bStates[a] != nil {
		t.Fatal("selected task left picker data behind")
	}

	a.run(cmdRunProjectTask)
	hs.until("project task picker reopened", func() bool { return len(a.pluginPick.items) > 0 })
	writeWave2BFile(t, manifest, `{"scripts":{"changed":"other"}}`)
	a.closePluginPicker(0)
	if len(options) != 1 || len(a.notes) == 0 || !strings.Contains(a.notes[len(a.notes)-1].message, "package.json") {
		t.Fatalf("changed manifest: %d launches, notes %+v", len(options), a.notes)
	}
}

func TestProjectTaskDiscoveryCancelsOnEscapeAndProjectSwitch(t *testing.T) {
	f, projects, tt := railFixture(t, workspaceFixture(t), workspaceFixture(t))
	tasks, _, err := taskrunner.Discover(t.Context(), projects[0].a.root)
	if err != nil || len(tasks) == 0 {
		t.Fatalf("task fixture: %v, %v", tasks, err)
	}
	opened := make(chan context.Context, 2)
	returning := make(chan struct{}, 2)
	old := discoverProjectTasks
	discoverProjectTasks = func(ctx context.Context, root string) ([]taskrunner.Task, []taskrunner.Issue, error) {
		opened <- ctx
		<-ctx.Done()
		returning <- struct{}{}
		return tasks, nil, nil
	}
	t.Cleanup(func() {
		projects[0].a.closeWave2BResources()
		discoverProjectTasks = old
	})
	a := projects[0].a
	for i := range 2 {
		a.run(cmdRunProjectTask)
		step(tt)
		select {
		case <-opened:
		case <-time.After(5 * time.Second):
			t.Fatal("task discovery did not begin")
		}
		if i == 0 {
			tt.Key(0, ui.KeyEscape)
		} else {
			f.activate(projects[1])
		}
		step(tt)
		select {
		case <-returning:
		case <-time.After(5 * time.Second):
			t.Fatal("leaving the task picker did not cancel discovery")
		}
		step(tt)
		if wave2bStates[a] != nil || a.pluginPick.open {
			t.Fatal("leaving the task picker retained state or accepted a stale discovery")
		}
	}
}

func TestProjectTaskReportsMissingToolsAndWindowsWrappers(t *testing.T) {
	hs := newHarness(t, false)
	path := hs.path("package.json")
	writeWave2BFile(t, path, `{"scripts":{"build":"check"}}`)
	tasks, _, err := taskrunner.Discover(t.Context(), hs.root)
	if err != nil || len(tasks) < 1 {
		t.Fatalf("discover: %v, %v", tasks, err)
	}
	a := hs.a
	oldOS, originalLookup, originalNew := hostOS, lookPath, newTaskTerminal
	t.Cleanup(func() { hostOS, lookPath, newTaskTerminal = oldOS, originalLookup, originalNew })
	newTaskTerminal = func(terminal.Options, *termstatus.Observer) (*terminal.Terminal, error) {
		t.Fatal("started without a direct executable")
		return nil, nil
	}
	hostOS = "linux"
	lookPath = func(string) (string, error) { return "", os.ErrNotExist }
	a.runProjectTask(hs.root, tasks[0], "build")
	if got := a.notes[len(a.notes)-1].message; got != fmt.Sprintf(wave2bText().TaskMissingTool, "npm") {
		t.Fatalf("missing npm: %q", got)
	}
	hostOS = "windows"
	lookPath = func(name string) (string, error) {
		if name != "npm.exe" {
			t.Fatalf("checked for %q, want npm.exe", name)
		}
		return filepath.Join(hs.root, "npm.cmd"), nil
	}
	a.runProjectTask(hs.root, tasks[0], "build")
	if got := a.notes[len(a.notes)-1].message; got != fmt.Sprintf(wave2bText().TaskWindowsTool, "npm") {
		t.Fatalf("Windows wrapper: %q", got)
	}
}

func TestProjectTaskExitKeepsOutputAndSCMFocus(t *testing.T) {
	if testing.Short() || hostOS == "windows" {
		t.Skip("uses a local POSIX terminal")
	}
	for _, location := range []string{"panel", "editor"} {
		t.Run(location, func(t *testing.T) {
			hs := newHarness(t, false)
			a := hs.a
			hs.gitRepo()
			a.showSourceControl()
			a.settings.TerminalLocation = location
			a.openTaskTerminal(hs.root, "test task", []string{
				"/bin/sh", "-c", "printf 'task output\n'; printf 'changed\n' > task-output.txt; exit 7",
			})
			if len(a.terms) != 1 {
				t.Fatalf("did not start the terminal: %v", a.errors)
			}
			s := a.terms[0]
			hs.settle()
			clickFeature(t, hs, locales.ScmCommitMessage())
			hs.tt.Type("SCM")
			hs.until("task exit footer", func() bool {
				return strings.Contains(s.term.Text(), wave2bText().TaskExited[:strings.Index(wave2bText().TaskExited, "%")])
			})
			output := s.term.Text()
			if !slices.Contains(a.terms, s) || s.exitCode != 7 || !strings.Contains(output, "task output") ||
				!strings.Contains(output, fmt.Sprintf(wave2bText().TaskExited, 7)) {
				t.Fatalf("task exit did not retain output and status: %q", output)
			}
			hs.settleGit()
			if _, ok := a.git.entries[hs.path("task-output.txt")]; !ok {
				t.Fatal("SCM did not refresh the task's file change")
			}

			a.rememberTabs()
			w := *a.window
			if len(w.PanelTerms) != 0 || w.TerminalOpen {
				t.Fatalf("task panel was persisted: %+v", w.Session)
			}
			for _, col := range w.Columns {
				for _, tab := range col.Tabs {
					if tab.Terminal {
						t.Fatalf("task tab was persisted: %+v", tab)
					}
				}
			}
			restored := newApp(&fakeHost{}, settings.Default(), &w)
			t.Cleanup(restored.shutdown)
			restored.start()
			if len(restored.terms) != 0 || restored.nextTerm != 0 {
				restored.closeTerminals()
				t.Fatal("session restore started a terminal for the task")
			}
			a.keyTerm = s
			a.removeTerminal(s)
			hs.settle()
			hs.tt.Type(" focus")
			hs.settle()
			if a.keyTerm != nil || len(a.terms) != 0 || a.git.message != "SCM focus" {
				t.Fatalf("closing task left terminal references or stole SCM focus: %q", a.git.message)
			}
		})
	}
}

func TestWave2BLeavesTerminalShortcutsToTerminal(t *testing.T) {
	if testing.Short() || hostOS == "windows" {
		t.Skip("uses a local POSIX terminal")
	}
	hs := newHarness(t, false)
	a := hs.a
	reads := wave2bTestData(t, t.TempDir())
	a.openTaskTerminal(hs.root, "terminal input", []string{"/bin/sh", "-c", "printf 'ready\n'; read line"})
	t.Cleanup(a.closeWave2BResources)
	hs.settle()
	hs.key(ui.Cmd|ui.Shift, ui.KeyB)
	hs.key(ui.Cmd|ui.Shift|ui.Alt, ui.KeyN)
	if *reads != 0 || wave2bStates[a] != nil {
		t.Fatal("workbench shortcuts ran while the terminal had focus")
	}
}

func TestWave2BColdFileOpenAndSessionRestore(t *testing.T) {
	reads := wave2bTestData(t, t.TempDir())
	old := discoverProjectTasks
	discoveries := make(chan struct{}, 8)
	discoverProjectTasks = func(context.Context, string) ([]taskrunner.Task, []taskrunner.Issue, error) {
		discoveries <- struct{}{}
		return nil, nil, nil
	}
	t.Cleanup(func() { discoverProjectTasks = old })
	hs := newHarness(t, false)
	hs.a.openFile(hs.path("main.go"), true)
	hs.settle()
	w := *hs.a.window
	restored := newApp(&fakeHost{}, settings.Default(), &w)
	t.Cleanup(restored.shutdown)
	tt := newUITester(restored.view, 1200, 760)
	for range 3 {
		step(tt)
	}
	restored.shutdown()
	restored.openProjectTasks()
	restored.openScratchpad()
	restored.insertSnippet()
	if *reads != 0 || len(discoveries) != 0 || wave2bStates[hs.a] != nil || wave2bStates[restored] != nil {
		t.Fatal("ordinary file open or restore acquired Wave 2B state")
	}
}

func init() {
	galleryStates = append(galleryStates, struct {
		name string
		set  func(*harness)
	}{"project-tasks", func(hs *harness) {
		hs.a.run(cmdRunProjectTask)
		hs.t.Cleanup(hs.a.closeWave2BResources)
	}})
}
