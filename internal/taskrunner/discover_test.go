package taskrunner

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

	"lidelle/internal/fileio"
)

func writeManifest(t *testing.T, root, name, text string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(root, name), []byte(text), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestDiscoverAllManifests(t *testing.T) {
	root := t.TempDir()
	writeManifest(t, root, "Makefile", "check: ; @echo ready\n")
	writeManifest(t, root, "package.json", `{"packageManager":"yarn@4.0.0","scripts":{"-bad":"no","two words;echo":"yes","build":"yes"}}`)
	for _, name := range []string{"go.mod", "Cargo.toml", "pyproject.toml", "pnpm-lock.yaml"} {
		writeManifest(t, root, name, "")
	}
	tasks, issues, err := Discover(t.Context(), root)
	if err != nil || len(issues) != 0 {
		t.Fatalf("discover: %v, %v", issues, err)
	}
	var got [][]string
	for _, task := range tasks {
		got = append(got, task.Argv)
		if err := task.Validate(); err != nil {
			t.Fatal(err)
		}
	}
	want := [][]string{
		{"make", "--", "check"}, {"yarn", "run", "build"}, {"yarn", "run", "two words;echo"},
		{"go", "build", "./..."}, {"go", "test", "./..."},
		{"cargo", "check"}, {"cargo", "test"}, {"cargo", "build"}, {"python", "-m", "build"},
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("argv = %q, want %q", got, want)
	}
	writeManifest(t, root, "package.json", `{"scripts":{"task":"other"}}`)
	if err := tasks[1].Validate(); !errors.Is(err, fileio.ErrChanged) {
		t.Fatalf("changed package validated: %v", err)
	}
}

func TestDiscoverManagerAndInvalidManifests(t *testing.T) {
	root := t.TempDir()
	writeManifest(t, root, "package.json", `{"packageManager":"unknown@1","scripts":{"lint":"yes"}}`)
	for _, step := range []struct{ lock, manager string }{
		{"", "npm"}, {"yarn.lock", "yarn"}, {"pnpm-lock.yaml", "pnpm"},
	} {
		if step.lock != "" {
			writeManifest(t, root, step.lock, "")
		}
		tasks, issues, err := Discover(t.Context(), root)
		if err != nil || len(issues) != 0 || len(tasks) != 1 || tasks[0].Argv[0] != step.manager {
			t.Fatalf("manager %s: %v, %v, %v", step.manager, tasks, issues, err)
		}
	}
	writeManifest(t, root, "package.json", `{"scripts":{"bad":42}}`)
	writeManifest(t, root, "Makefile", strings.Repeat("x", maxManifestBytes+1))
	writeManifest(t, root, "go.mod", "")
	if err := os.Mkdir(filepath.Join(root, "Cargo.toml"), 0o700); err != nil {
		t.Fatal(err)
	}
	tasks, issues, err := Discover(t.Context(), root)
	if err != nil || len(issues) != 3 || len(tasks) != 2 || tasks[0].Manifest != "go.mod" {
		t.Fatalf("invalid manifests: %v, %v, %v", tasks, issues, err)
	}
}

func TestDiscoverEmptyAndCanceled(t *testing.T) {
	root := t.TempDir()
	tasks, issues, err := Discover(t.Context(), root)
	if err != nil || len(issues)+len(tasks) != 0 {
		t.Fatalf("empty project: %v, %v, %v", tasks, issues, err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, _, err := Discover(ctx, root); !errors.Is(err, context.Canceled) {
		t.Fatalf("canceled discovery: %v", err)
	}
}
