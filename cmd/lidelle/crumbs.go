package main

import (
	"os"
	"path/filepath"
	"slices"
	"strings"

	"github.com/egoist/mygo/i18n"
	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/remote"
	"lidelle/internal/symbols"
	"lidelle/internal/vfs"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

// crumb is a part of a file's path as the breadcrumbs show it: its name,
// and the folder it names, "" for the file itself or a name that is no
// folder, as a commit's.
type crumb struct {
	name, dir string
}

type pathCrumbs struct {
	path, root, home, locale string
	parts                    []crumb
	labels, keys             []string
}

func (p *pathCrumbs) update(path, root, home string) {
	locale := i18n.Locale()
	if p.path == path && p.root == root && p.home == home && p.locale == locale {
		return
	}
	p.path, p.root, p.home, p.locale = path, root, home, locale
	p.parts = crumbsOf(path, root, home)
	p.labels, p.keys = make([]string, len(p.parts)), make([]string, len(p.parts))
	msgs := locales.In(locale)
	for i, part := range p.parts {
		if part.dir != "" {
			p.labels[i] = msgs.CrumbsFolderTip(part.name)
			p.keys[i] = "crumb:" + part.dir
		} else {
			p.labels[i] = msgs.CrumbsCurrentFileTip(part.name)
		}
	}
}

// crumbsOf returns the crumbs of a file's path: from the folder open in
// the window when the file is in it, else from the home folder, as ~, the
// host of a remote file, or the root of the file system.
func crumbsOf(path, root, home string) []crumb {
	sep := string(filepath.Separator)
	var out []crumb
	base, rel := "", path
	switch host, rp, ok := remote.Split(path); {
	case root != "" && path != root && remote.Contains(root, path):
		base = root
		rel, _ = remote.Rel(root, path)
	case ok:
		if kind, _ := remote.KindOf(path); kind == remote.KindWSL {
			base = remote.WSLPath(host, "/")
		} else {
			base = remote.Path(host, "/")
		}
		rel = strings.TrimPrefix(rp, "/")
		out = append(out, crumb{host, base})
	case home != "" && strings.HasPrefix(path, home+sep):
		base, rel = home, path[len(home)+1:]
		out = append(out, crumb{"~", base})
	default:
		vol := filepath.VolumeName(path)
		base = vol + sep
		rel = strings.TrimPrefix(path[len(vol):], sep)
		if vol != "" {
			out = append(out, crumb{vol, base})
		}
	}
	parts := strings.Split(filepath.ToSlash(rel), "/")
	dir := base
	for i, part := range parts {
		if part == "" {
			continue
		}
		dir = remote.Join(dir, part)
		if i == len(parts)-1 {
			out = append(out, crumb{part, ""})
		} else {
			out = append(out, crumb{part, dir})
		}
	}
	return out
}

// crumbsPicker is the box a folder of the breadcrumbs opens, with the
// files in the folder as a tree of its own: what it opens and chooses
// leaves the Explorer as it is, and it reads its folders itself, so that
// it works for files outside the folder open, and on a host.
type crumbsPicker struct {
	open bool
	// col and tab are where the breadcrumbs were clicked, file the path
	// of the tab's file then, and dir the folder clicked.
	col       *column
	tab       *colTab
	file, dir string
	// gen counts the boxes opened: what a read for an earlier one posts
	// back is dropped.
	gen      int
	tree     crumbRows[string]
	dirsOpen *ui.Set[string]
	sel      int
	view     ui.Element
	// focus gives the tree the keyboard as it shows, and reveal chooses
	// the row of the entry on the way to the file, once it shows.
	focus  bool
	reveal string

	kids    map[string][]string
	dirs    map[string]bool
	loading map[string]bool
	errs    map[string]string

	// heads makes the box the document's headings, as heading crumb at of
	// the breadcrumbs opened it, in outline.
	heads           bool
	at              int
	outline         *ui.Set[int]
	headings        crumbRows[int]
	selectedHeading *ui.Signal[int]
	// query filters the headings; filter is what it found, for the
	// version of the outline it was found in.
	query  string
	filter headingFilter

	// self makes the box the symbols of the file itself, as the file's
	// name of the breadcrumbs opened it: every declaration of the
	// document, or its headings, which go to symbol lists too, in the
	// order of the document.
	self bool
	syms []symbols.Symbol
}

// openCrumbs opens the box of the folder dir of the breadcrumbs of tab t
// of column col, or closes it if it is the one open.
func (a *app) openCrumbs(col *column, t *colTab, dir string) {
	k := &a.crumbs
	if k.open && k.tab == t && !k.heads && k.dir == dir {
		k.open = false
		return
	}
	file := t.path()
	reveal := file
	for reveal != "" && remote.Dir(reveal) != dir && remote.Dir(reveal) != reveal {
		reveal = remote.Dir(reveal)
	}
	*k = crumbsPicker{
		open: true, col: col, tab: t, file: file, dir: dir, gen: k.gen + 1,
		dirsOpen: ui.NewSet[string](), sel: -1, focus: true, reveal: reveal,
		kids: map[string][]string{}, dirs: map[string]bool{dir: true}, loading: map[string]bool{}, errs: map[string]string{},
	}
	a.crumbsLoad(dir)
}

// crumbsLoad reads a folder of the box in the background, unless it was.
func (a *app) crumbsLoad(dir string) {
	k := &a.crumbs
	if _, ok := k.kids[dir]; ok || k.loading[dir] {
		return
	}
	k.loading[dir] = true
	delete(k.errs, dir)
	gen := k.gen
	bg.Go(func() {
		defer recoverCrash()
		entries, err := vfs.ReadDir(dir)
		a.post(func() {
			if a.crumbs.gen != gen {
				return // another box, or none, since
			}
			delete(k.loading, dir)
			if err != nil {
				k.errs[dir] = err.Error()
				return
			}
			kids, dirs := workspace.SortEntries(dir, entries)
			for d := range dirs {
				k.dirs[d] = true
			}
			k.kids[dir] = kids
		})
	})
}

// crumbsValid reports whether the box still belongs to what shows: its
// tab, shown in its column, with the same file.
func (a *app) crumbsValid() bool {
	k := &a.crumbs
	return slices.Contains(a.cols, k.col) && k.col.tab() == k.tab && k.tab.path() == k.file
}

// closeCrumbs closes the box, dropping what it read.
func (a *app) closeCrumbs() {
	a.crumbs = crumbsPicker{gen: a.crumbs.gen + 1}
}

// crumbsOpen shows a file chosen in the box in the column whose
// breadcrumbs opened it, as a preview, with the keyboard, and closes the
// box.
func (a *app) crumbsOpen(path string) {
	col := a.crumbs.col
	a.closeCrumbs()
	if !slices.Contains(a.cols, col) {
		col = a.fileColumn()
	}
	if i := col.showingFile(path); i >= 0 {
		a.activate(col, i, true)
		return
	}
	a.previewIn(col, func(at int) {
		a.opening = true
		a.openFileIn(col, at, path, true)
		a.opening = false
	})
}

// crumbsBox attaches a popup to a retained breadcrumb button.
func (a *app) crumbsBox(anchor ui.Element, matches func(*crumbsPicker) bool) {
	open := ui.NewSignal(false)
	ui.Watch(func() bool {
		a.uiChanges()
		k := &a.crumbs
		return k.open && matches(k) && a.crumbsValid()
	}, func(show, _ bool) { open.Set(show) })
	ui.Watch(open.Get, func(show, was bool) {
		if was && !show && matches(&a.crumbs) {
			a.closeCrumbs()
			a.changed()
		}
	})
	ui.PopoverBase(anchor, open, func(panel ui.Element) {
		k := &a.crumbs
		label := locales.CrumbsFolderTip(filepath.Base(k.dir))
		switch {
		case k.heads:
			label = locales.CrumbsHeadings()
		case k.self:
			label = locales.CrumbsCurrentFileTip(filepath.Base(k.file))
		}
		dropIn(a.floating(panel.Style(style.Width(300), style.Radius(8), style.Padding(4), style.Gap(0)), false), 4).
			Role(ui.RoleDialog).Label(label)
		panel.Children(func() {
			switch {
			case k.heads:
				a.headingsTree(k.tab.ed)
			case k.self:
				a.fileSymbols(k.tab.ed)
			default:
				ui.DynamicOn(func() string {
					a.uiChanges()
					return k.errs[k.dir]
				}, func(err string) {
					if err != "" {
						ui.Text(locales.RemoteCouldNotRead(filepath.Base(k.dir), err)).Style(style.FontSize(12.5), style.TextColor(style.Palette.Danger), style.Padding(6, 10))
					}
				})
				ui.Show(func() bool {
					a.uiChanges()
					_, read := k.kids[k.dir]
					return !read && k.errs[k.dir] == ""
				}, func() { crumbNote(locales.Loading()) })
				ui.Show(func() bool {
					a.uiChanges()
					kids, read := k.kids[k.dir]
					return read && len(kids) == 0
				}, func() { crumbNote(locales.CrumbsEmpty()) })
				ui.Show(func() bool { a.uiChanges(); return len(k.kids[k.dir]) > 0 }, a.crumbsTree)
			}
		})
	})
}

func crumbNote(text string) {
	ui.Text(text).Style(style.FontSize(12.5), style.TextColor(style.Palette.TextMuted), style.Padding(6, 10), style.MaxWidth(style.Percent(100)))
}

// crumbsMaxH is the most the box's tree is tall, before it scrolls.
const crumbsMaxH = 360
const crumbsRowH = explorerRowH + 4

func crumbsTreeH(rows int) float32 { return min(float32(rows)*crumbsRowH, crumbsMaxH) }

type crumbRows[K comparable] struct {
	visible []K
}

func (r crumbRows[K]) Rows() int    { return len(r.visible) }
func (r crumbRows[K]) Item(i int) K { return r.visible[i] }

func visibleCrumbs[K comparable](rows, roots []K, open *ui.Set[K], children func(K) []K) []K {
	for _, root := range roots {
		rows = append(rows, root)
		if open.Has(root) {
			rows = visibleCrumbs(rows, children(root), open, children)
		}
	}
	return rows
}

func (a *app) crumbsTree() {
	k := &a.crumbs
	roots := func() []string { a.uiChanges(); return k.kids[k.dir] }
	children := func(path string) []string {
		a.uiChanges()
		if kids, read := k.kids[path]; read || !k.dirs[path] {
			return kids
		}
		return []string{}
	}
	rows := ui.NewMemoFunc(func() []string { return visibleCrumbs(nil, roots(), k.dirsOpen, children) }, slices.Equal[[]string])
	selected := ui.NewSignal(k.reveal)
	open := func(path string) {
		if !k.dirs[path] {
			a.crumbsOpen(path)
			a.changed()
			return
		}
		k.dirsOpen.Toggle(path)
	}
	out := ui.Tree(roots, func(path string) string { return path }, children, func(path string, _ ui.TreeRow) {
		name := filepath.Base(path)
		row := ui.Row().Style(style.Grow(1), style.Gap(6), style.Align(style.Center), style.Height(explorerRowH)).
			Label(name).OnClick(func() { selected.Set(path); open(path) })
		row.Children(func() {
			ui.Icon(func() *ui.SVG {
				a.uiChanges()
				if k.dirs[path] {
					icon, _ := folderIcon(a.pal, path, k.dirsOpen.Has(path))
					return icon
				}
				icon, _ := fileIcon(a.pal, path)
				return icon
			}).Style(style.FontSize(14), style.TextColor(func() style.Color {
				a.uiChanges()
				if k.dirs[path] {
					_, color := folderIcon(a.pal, path, k.dirsOpen.Has(path))
					return color
				}
				_, color := fileIcon(a.pal, path)
				return color
			}))
			label := ui.Text(name).Style(style.FontSize(13), style.SingleLine(true), style.Shrink(1), style.TextColor(style.Palette.Text))
			if path == k.file {
				label.Style(style.FontWeight(600))
			}
			ui.Show(func() bool { return k.dirsOpen.Has(path) }, func() {
				ui.Spacer()
				ui.Text(func() string {
					a.uiChanges()
					switch {
					case k.errs[path] != "":
						return k.errs[path]
					case k.loading[path]:
						return locales.Loading()
					case len(k.kids[path]) == 0:
						return locales.CrumbsEmpty()
					}
					return ""
				}).Style(style.FontSize(11), style.TextColor(style.Palette.TextMuted), style.SingleLine(true))
			})
		})
	}).Expanded(k.dirsOpen).Select(selected).RowHeight(crumbsRowH).Indent(treeStep).
		Style(style.Height(func() style.Length { return style.Length(crumbsTreeH(len(rows.Get()))) })).
		OnActivate(open).RowLabel(filepath.Base)
	out.Element.Key("crumbs-tree").Ref(&k.view).AutoFocus()
	ui.WatchFunc(func() []string { return k.dirsOpen.Keys() }, func(paths, _ []string) {
		for _, path := range paths {
			a.crumbsLoad(path)
		}
	}, slices.Equal[[]string])
	ui.Watch(func() int { return slices.Index(rows.Get(), selected.Get()) }, func(i, _ int) {
		k.sel = i
		k.tree.visible = rows.Peek()
		if k.reveal != "" && i >= 0 {
			out.ScrollTo(i, 0)
			k.reveal = ""
		}
	})
}

// homeDir is the user's home folder, "" when it is not known.
func homeDir() string {
	home, _ := os.UserHomeDir()
	return home
}
