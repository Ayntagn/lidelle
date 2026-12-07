package main

import (
	"path/filepath"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

type explorerFiles struct {
	pressing bool
	Open     *ui.Set[string]
	List     *ui.TreeElement[string, string]
	model    *ui.Signal[explorerTree]
	choice   *ui.Signal[string]
	scroll   *ui.ScrollState
	reveal   *ui.Signal[string]
	paths    []string
	indices  map[string]int
}

func newExplorerFiles() *explorerFiles {
	return &explorerFiles{
		Open: ui.NewSet[string](), model: ui.NewSignalFunc(explorerTree{}, nil),
		choice: ui.NewSignal(""), scroll: ui.NewScrollState(), reveal: ui.NewSignal(""),
		indices: make(map[string]int),
	}
}

func (f *explorerFiles) Rows() int { return len(f.paths) }

func (f *explorerFiles) Item(i int) string { return f.paths[i] }

func (f *explorerFiles) Depth(i int) int { return f.model.Peek().rows[f.paths[i]].depth }

// explorerTree is the visible tree. A compact row keeps the last folder's
// real path as its identity, so every file action uses that folder.
type explorerTree struct {
	compact  bool
	roots    []string
	children func(string) []string
	rows     map[string]explorerRow
	// members maps every folder in a compact row to that row's path.
	members map[string]string
	// inspected includes collapsed folders whose entries decide whether
	// a row can be compacted. Remote polling must keep these current too.
	inspected map[string]bool
	// pending bounds automatic reads across frames, especially over SSH.
	pending map[string]bool
}

type explorerRow struct {
	first, name, parent string
	depth               int
	visible             bool
}

func (a *app) toggleCompactFolders() {
	a.settings.ExplorerCompactFolders = !a.settings.ExplorerCompactFolders
	a.settings.Changed()
}

// explorerRows projects only the visible branches, reading each single
// folder chain in the background even when its row is collapsed.
func (a *app) explorerRows() explorerTree {
	previous := a.explorer
	// Arrows and keyboard navigation change the last folder's state.
	// Carry it to the hidden ancestors, including before uncompacting or
	// a disk change splits a chain, so those folders keep the same state.
	if previous.compact {
		for path, row := range previous.rows {
			for dir := remote.Dir(path); dir != path && len(dir) >= len(row.first); {
				if a.files.Open.Has(path) {
					a.files.Open.Add(dir)
				} else if !remote.Contains(dir, a.selectInTree) || remote.Clean(a.selectInTree) == remote.Clean(dir) {
					// A reveal waiting for a file new in a hidden folder
					// keeps that folder open until the tree lists the file.
					a.files.Open.Delete(dir)
				}
				next := remote.Dir(dir)
				if next == dir {
					break
				}
				dir = next
			}
		}
	}
	v := explorerTree{
		compact: a.settings.ExplorerCompactFolders,
		rows:    make(map[string]explorerRow, len(previous.rows)),
		members: make(map[string]string, len(previous.members)),
		pending: previous.pending,
	}
	wasCompact, previousMembers := previous.compact, previous.members
	t := a.tree
	filtered := a.filter.previous != nil
	kidsOf, isDir := t.Children, t.IsDir
	if filtered {
		paths := a.filter.projection
		kidsOf = func(path string) []string { return paths.children[path] }
		isDir = a.explorerIsDir
	}
	if v.compact {
		v.inspected = map[string]bool{}
		if v.pending == nil {
			v.pending = map[string]bool{}
		}
		for path := range v.pending {
			if !t.Loading(path) {
				delete(v.pending, path)
			}
		}
	}
	probe := func(path string) {
		v.inspected[path] = true
		if t.Loaded(path) || t.Loading(path) || len(v.pending) >= 8 {
			return
		}
		t.Load(path)
		if t.Loading(path) {
			v.pending[path] = true
		}
	}
	v.children = func(parent string) []string {
		if !isDir(parent) {
			return nil
		}
		row := v.rows[parent]
		visible := parent == a.root || row.visible && a.files.Open.Has(parent)
		depth := row.depth + 1
		if parent == a.root {
			depth = 0
		}
		if visible && !filtered {
			t.Load(parent)
		}
		kids := kidsOf(parent)
		if kids == nil {
			return nil
		}
		paths := kids
		if v.compact {
			paths = make([]string, 0, len(kids))
		}
		for _, first := range kids {
			path, name := first, filepath.Base(first)
			if v.compact && (parent == a.root || !workspace.Skipped(filepath.Base(parent))) {
				// Bound automatic traversal, including directory symlink cycles.
				// Longer chains continue on another row when expanded.
				for count := 1; count < 64 && isDir(path) && !workspace.Skipped(filepath.Base(path)); count++ {
					if visible && !filtered {
						probe(path)
					}
					children := kidsOf(path)
					if len(children) != 1 || !isDir(children[0]) || workspace.Skipped(filepath.Base(children[0])) {
						break
					}
					if filtered && t.Loaded(path) {
						// Filtering out siblings should not turn a known
						// branching directory into a compact chain.
						actual := t.Children(path)
						if len(actual) != 1 || actual[0] != children[0] {
							break
						}
					}
					path = children[0]
					// A slash on every system, as VS Code shows chains.
					name += "/" + filepath.Base(path)
				}
				// A newly compacted chain keeps its first folder's state,
				// including branches first shown after the setting changed.
				if (!wasCompact || previousMembers[first] == "") && a.files.Open.Has(first) {
					a.files.Open.Add(path)
				}
				// A chain read in several frames keeps an expansion made
				// before its final folder was known.
				if visible && wasCompact {
					if old := previousMembers[first]; old != "" && old != path && a.files.Open.Has(old) {
						a.files.Open.Add(path)
					}
				}
			}
			if visible {
				for dir := path; len(dir) >= len(first); {
					v.members[dir] = path
					next := remote.Dir(dir)
					if next == dir {
						break
					}
					dir = next
				}
			}
			v.rows[path] = explorerRow{first: first, name: name, parent: parent, depth: depth, visible: visible}
			if v.compact {
				paths = append(paths, path)
			}
		}
		return paths
	}
	v.roots = v.children(a.root)
	return v
}

// chainLetter is what Git has of the folders of a row, from first to its
// last, path: a file deleted from a folder hidden in the row marks it too.
func (a *app) chainLetter(path, first string) byte {
	var letter byte
	for dir := path; len(dir) >= len(first); {
		for _, ctx := range a.rootRepositoryList() {
			if next := ctx.git.dirs[dir]; letterRank(next) > letterRank(letter) {
				letter = next
			}
		}
		next := remote.Dir(dir)
		if next == dir {
			break
		}
		dir = next
	}
	return letter
}

// chainLink reports whether a row is a symbolic link, or has one among
// the folders of its chain, from first to its last, path.
func (a *app) chainLink(path, first string) bool {
	for dir := path; len(dir) >= len(first); {
		if a.tree.IsLink(dir) {
			return true
		}
		next := remote.Dir(dir)
		if next == dir {
			break
		}
		dir = next
	}
	return false
}

// linkMark marks a symbolic link after its name.
func (a *app) linkMark() {
	ui.Icon(iconLink()).Style(s.FontSize(11), s.TextColor(func() s.Color { a.uiChanges(); return a.pal.faint }), s.NoShrink(true)).Tooltip(locales.SymbolicLink())
}

func (a *app) explorerDirVisible(dir string) bool {
	if saved := a.filter.previous; saved != nil {
		// The temporary projection changes neither remote polling nor
		// the set of directories the ordinary tree would keep current.
		return saved.files.Open.Has(dir) || a.settings.ExplorerCompactFolders && saved.explorer.inspected[dir]
	}
	return a.files.Open.Has(dir) || a.settings.ExplorerCompactFolders && a.explorer.inspected[dir]
}

// selection finds the row containing a path, or its nearest
// visible parent when a change on disk splits a collapsed compact row.
func (v explorerTree) selection(path string) string {
	for path != "" {
		if row := v.members[path]; row != "" {
			return row
		}
		parent := remote.Dir(path)
		if parent == path {
			break
		}
		path = parent
	}
	return ""
}
