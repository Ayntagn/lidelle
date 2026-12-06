// Package taskrunner finds commands advertised by project manifests.
package taskrunner

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"unicode"

	"lidelle/internal/fileio"
)

const (
	maxManifestBytes    = 1 << 20
	maxTasksPerManifest = 100
	maxTaskNameBytes    = 256
)

// Task can be passed to a terminal as argv. Validate checks that the
// manifest which offered it has the same version before launch.
type Task struct {
	Manifest string
	Argv     []string
	version  fileio.Version
}

func (t Task) Validate() error { return t.version.Check() }

// Issue describes an unreadable or invalid manifest. Other manifests can
// still offer tasks.
type Issue struct {
	Manifest string
	Err      error
}

// Discover looks at the local project root and never runs its tools.
func Discover(ctx context.Context, root string) ([]Task, []Issue, error) {
	if err := ctx.Err(); err != nil {
		return nil, nil, err
	}
	info, err := os.Stat(root)
	if err != nil {
		return nil, nil, err
	}
	if !info.IsDir() {
		return nil, nil, fmt.Errorf("%s: expected a project directory", root)
	}
	var tasks []Task
	var issues []Issue
	for _, name := range []string{"Makefile", "package.json", "go.mod", "Cargo.toml", "pyproject.toml"} {
		if err := ctx.Err(); err != nil {
			return nil, nil, err
		}
		path := filepath.Join(root, name)
		version, err := fileio.InspectStamp(ctx, path)
		var commands [][]string
		if err == nil && version.Exists {
			if !version.Info().Mode().IsRegular() {
				err = fmt.Errorf("expected a regular file")
			} else {
				commands, err = manifestCommands(ctx, root, name, path, version)
			}
		}
		if err != nil {
			issues = append(issues, Issue{name, err})
			continue
		}
		for _, argv := range commands {
			tasks = append(tasks, Task{Manifest: name, Argv: argv, version: version})
		}
	}
	if err := ctx.Err(); err != nil {
		return nil, nil, err
	}
	return tasks, issues, nil
}

func manifestCommands(ctx context.Context, root, name, path string, version fileio.Version) ([][]string, error) {
	switch name {
	case "go.mod":
		return [][]string{{"go", "build", "./..."}, {"go", "test", "./..."}}, nil
	case "Cargo.toml":
		return [][]string{{"cargo", "check"}, {"cargo", "test"}, {"cargo", "build"}}, nil
	case "pyproject.toml":
		return [][]string{{"python", "-m", "build"}}, nil
	}
	data, err := readManifest(ctx, path, version)
	if err != nil {
		return nil, err
	}
	if name == "package.json" {
		return nodeCommands(root, data)
	}
	var commands [][]string
	for _, target := range makeTargets(ctx, string(data)) {
		commands = append(commands, []string{"make", "--", target})
	}
	return commands, nil
}

func readManifest(ctx context.Context, path string, version fileio.Version) ([]byte, error) {
	if version.Size > maxManifestBytes {
		return nil, fileio.ErrTooLarge
	}
	f, info, err := fileio.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	if !fileio.SameVersion(info, version.Info()) {
		return nil, fileio.ErrChanged
	}
	var buf bytes.Buffer
	n, err := fileio.Copy(ctx, &buf, io.LimitReader(f, maxManifestBytes+1))
	if err != nil {
		return nil, err
	}
	if n > maxManifestBytes {
		return nil, fileio.ErrTooLarge
	}
	return buf.Bytes(), version.Check()
}

func nodeCommands(root string, data []byte) ([][]string, error) {
	var pkg *struct {
		PackageManager string            `json:"packageManager"`
		Scripts        map[string]string `json:"scripts"`
	}
	if err := json.Unmarshal(data, &pkg); err != nil {
		return nil, err
	}
	if pkg == nil {
		return nil, fmt.Errorf("expected a package object")
	}
	manager := packageManager(root, pkg.PackageManager)
	var names []string
	for name := range pkg.Scripts {
		if name != "" && len(name) <= maxTaskNameBytes && !strings.HasPrefix(name, "-") &&
			strings.IndexFunc(name, unicode.IsControl) < 0 {
			names = append(names, name)
		}
	}
	slices.Sort(names)
	var commands [][]string
	for _, name := range names[:min(len(names), maxTasksPerManifest)] {
		commands = append(commands, []string{manager, "run", name})
	}
	return commands, nil
}

func packageManager(root, field string) string {
	name, _, _ := strings.Cut(field, "@")
	switch name {
	case "npm", "pnpm", "yarn":
		return name
	}
	for _, lock := range []struct{ file, manager string }{
		{"pnpm-lock.yaml", "pnpm"}, {"yarn.lock", "yarn"},
	} {
		if info, err := os.Lstat(filepath.Join(root, lock.file)); err == nil && info.Mode().IsRegular() {
			return lock.manager
		}
	}
	return "npm"
}
