package main

import (
	"cmp"
	"path/filepath"
	"slices"
	"strings"

	s "github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/remote"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

var iconExplorerFilter = lucide(`<path d="M4 7h16M7 12h10M10 17h4"/>`)

// explorerFilter holds a separate list while filtering, so its layout,
// selection and scroll anchor cannot move the ordinary Explorer's.
type explorerFilter struct {
	query             string
	focus             bool
	previous          *explorerFilterSnapshot
	normalized        string
	indexGen, treeGen int
	projection        filteredPaths
}

type explorerFilterSnapshot struct {
	files        *explorerFiles
	explorer     explorerTree
	row          int
	selected     *ui.Set[string]
	anchor       string
	selectInTree string
}

// filteredPaths contains only matching paths and the directories leading
// to them. Directories are marked even when the file tree has yet to
// read them, so typing can project the cached index without remote I/O.
type filteredPaths struct {
	entries  map[string]bool
	children map[string][]string
}

func newFilteredPaths(root, query string, index []string, tree *workspace.Tree) filteredPaths {
	paths := filteredPaths{entries: map[string]bool{root: true}, children: map[string][]string{root: {}}}
	terms := strings.Fields(strings.ToLower(query))
	match := func(rel string) bool {
		rel = strings.ToLower(rel)
		for _, term := range terms {
			if !strings.Contains(rel, term) {
				return false
			}
		}
		return true
	}
	add := func(path string, dir bool) {
		for {
			if wasDir, seen := paths.entries[path]; seen {
				paths.entries[path] = dir || wasDir
				if dir && paths.children[path] == nil {
					paths.children[path] = []string{}
				}
				return
			}
			parent := remote.Dir(path)
			if parent == path {
				return
			}
			paths.entries[path] = dir
			if dir && paths.children[path] == nil {
				paths.children[path] = []string{}
			}
			paths.children[parent] = append(paths.children[parent], path)
			path, dir = parent, true
		}
	}
	for _, rel := range index {
		if match(rel) {
			add(remote.Join(root, rel), false)
		}
	}
	if tree != nil {
		// Include listed entries Quick Open omits, such as empty
		// directories, ignored files and files below its indexing limit.
		var visit func(string)
		visit = func(dir string) {
			for _, path := range tree.Children(dir) {
				isDir := tree.IsDir(path)
				if match(tree.Rel(path)) {
					add(path, isDir)
				}
				if isDir && tree.Loaded(path) {
					visit(path)
				}
			}
		}
		visit(root)
	}
	for _, children := range paths.children {
		slices.SortFunc(children, func(a, b string) int {
			if paths.entries[a] != paths.entries[b] {
				if paths.entries[a] {
					return -1
				}
				return 1
			}
			a, b = filepath.Base(a), filepath.Base(b)
			return cmp.Or(cmp.Compare(strings.ToLower(a), strings.ToLower(b)), cmp.Compare(a, b))
		})
	}
	return paths
}

func (a *app) syncExplorerFilter() {
	f := &a.filter
	query := strings.ToLower(strings.Join(strings.Fields(f.query), " "))
	if query == "" {
		if saved := f.previous; saved != nil {
			a.files, a.explorer = saved.files, saved.explorer
			a.fileRow, a.explorerSel, a.explorerAnchor = saved.row, saved.selected, saved.anchor
			a.selectInTree = saved.selectInTree
			a.treeOpening = treeOpening{}
			// A filtered preview can open another file. Keep the Explorer's
			// restored selection until a subsequent tab change.
			a.treeSynced = ""
			if tab := a.activeTab(); tab != nil {
				a.treeSynced = tab.path()
			}
			f.previous, f.projection, f.normalized = nil, filteredPaths{}, ""
		}
		return
	}
	a.refreshIndex()
	gen := a.tree.Gen()
	if f.previous != nil && f.normalized == query && f.indexGen == a.indexGen && f.treeGen == gen {
		return
	}
	chosen := a.explorerChoice()
	if f.previous == nil {
		f.previous = &explorerFilterSnapshot{
			files: a.files, explorer: a.explorer, row: a.fileRow,
			selected: a.explorerSel, anchor: a.explorerAnchor, selectInTree: a.selectInTree,
		}
		a.files = newExplorerFiles()
		a.explorer = explorerTree{}
		a.fileRow, a.explorerSel, a.explorerAnchor = -1, ui.NewSet[string](), ""
		a.treeOpening = treeOpening{}
	}
	f.normalized, f.indexGen, f.treeGen = query, a.indexGen, gen
	f.projection = newFilteredPaths(a.root, query, a.index, a.tree)
	a.files.Open.Clear()
	for dir, kids := range f.projection.children {
		if len(kids) > 0 {
			a.files.Open.Add(dir)
		}
	}
	a.selectInTree = ""
	if _, shows := f.projection.entries[chosen]; shows {
		a.selectInTree = chosen
	}
}

func (a *app) explorerOpenForSession() *ui.Set[string] {
	if saved := a.filter.previous; saved != nil {
		return saved.files.Open
	}
	return a.files.Open
}

func (a *app) explorerIsDir(path string) bool {
	return a.filter.projection.entries[path] || a.tree != nil && a.tree.IsDir(path)
}

func (a *app) focusExplorerFilter() {
	if a.root == "" {
		return
	}
	a.focusFiles, a.filter.focus = false, true
	a.openExplorerPane()
}

func (a *app) explorerFilterFooter() {
	f := &a.filter
	query := ui.NewSignal(f.query)
	ui.Watch(query.Get, func(value, _ string) {
		if value != f.query {
			f.query = value
			a.changed()
		}
	})
	ui.Watch(func() string {
		a.uiChanges()
		return f.query
	}, func(value, _ string) { query.Set(value) })
	ui.Row().Key("explorer-filter").Style(s.Padding(4, 6, 6, 6), s.NoShrink(true), s.Align(s.Center)).Children(func() {
		in := ui.SearchField(query).Placeholder(locales.ExplorerFilterFiles())
		el := in.Key("explorer-filter-input").Style(s.Grow(1), s.MinWidth(0))
		el.OnKey(func(ev ui.KeyEvent) bool {
			if ev.Mods != 0 || ev.Key != ui.KeyEscape {
				return false
			}
			f.query = ""
			query.Set("")
			a.focusFiles = true
			a.changed()
			return true
		})
		a.textKeys(el)
		ui.Watch(a.uiChanges, func(_, _ uint64) {
			if f.focus {
				f.focus = false
				el.AutoFocus()
			}
		})
		ui.Show(func() bool { return query.Get() == "" }, func() {
			label := a.withKey(locales.CmdViewFilterExplorer(), "view.filterExplorer")
			a.iconButton(iconExplorerFilter(), label, false).OnClick(func() { el.Focus() })
		}, func() {
			a.iconButton(iconX(), locales.ExplorerClearFilter(), false).OnClick(func() {
				query.Set("")
				el.Focus()
			})
		})
	})
}
