package main

import (
	"io/fs"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/remote"
	"lidelle/internal/vfs"
	"lidelle/locales"
)

func relatedFileSupported(filename string) bool {
	switch filepath.Ext(filename) {
	case ".go", ".ts", ".h", ".c", ".cpp", ".m":
		return true
	}
	return false
}

// relatedFileCandidates is a fixed, same-directory search. Test suffixes
// are checked before the source extension so jumping back is symmetric.
func relatedFileCandidates(filename string) []string {
	base := filepath.Base(filename)
	if _, file, ok := remote.Split(filename); ok {
		base = path.Base(file)
	}
	dir := remote.Dir(filename)
	candidates := func(stem string, suffixes ...string) []string {
		paths := make([]string, len(suffixes))
		for i, suffix := range suffixes {
			paths[i] = remote.Join(dir, stem+suffix)
		}
		return paths
	}
	if stem, ok := strings.CutSuffix(base, "_test.go"); ok {
		return candidates(stem, ".go")
	}
	if stem, ok := strings.CutSuffix(base, ".test.ts"); ok {
		return candidates(stem, ".ts")
	}
	if stem, ok := strings.CutSuffix(base, ".spec.ts"); ok {
		return candidates(stem, ".ts")
	}
	ext := path.Ext(base)
	stem := strings.TrimSuffix(base, ext)
	switch ext {
	case ".go":
		return candidates(stem, "_test.go")
	case ".h":
		return candidates(stem, ".c", ".cpp", ".m")
	case ".c", ".cpp", ".m":
		return candidates(stem, ".h")
	case ".ts":
		return candidates(stem, ".test.ts", ".spec.ts")
	}
	return nil
}

type relatedFileProbe struct {
	root, file string
	editor     *editor
	column     *column
	focus      pane
	focused    bool
	pickEpoch  int
	pickItem   *pickItem
	paths      []string
	stat       relatedFileStat
	result     *relatedFileResult
}

type relatedFileStat func([]string) (map[string]fs.FileInfo, error)

type relatedFileResult struct {
	found []string
	err   error
}

type relatedFileWork struct {
	probe   *relatedFileProbe
	running bool
}

// Hold a worker slot until its StatMany returns, even after cancellation.
// A newer request replaces the desired probe without launching another
// worker. The lock serializes cancellation with posting the result.
var relatedFileProbes struct {
	sync.Mutex
	active atomic.Int32
	work   map[*app]*relatedFileWork
}

func (a *app) relatedFileProbe() *relatedFileProbe {
	if relatedFileProbes.active.Load() == 0 {
		return nil
	}
	relatedFileProbes.Lock()
	defer relatedFileProbes.Unlock()
	if work := relatedFileProbes.work[a]; work != nil {
		return work.probe
	}
	return nil
}

func (a *app) forgetRelatedFileWork() {
	delete(relatedFileProbes.work, a)
	if len(relatedFileProbes.work) == 0 {
		relatedFileProbes.work = nil
	}
}

func (a *app) takeRelatedFileProbe(want *relatedFileProbe) *relatedFileProbe {
	if relatedFileProbes.active.Load() == 0 {
		return nil
	}
	relatedFileProbes.Lock()
	defer relatedFileProbes.Unlock()
	work := relatedFileProbes.work[a]
	if work == nil || work.probe == nil || want != nil && work.probe != want {
		return nil
	}
	p := work.probe
	work.probe = nil
	relatedFileProbes.active.Add(-1)
	if !work.running {
		a.forgetRelatedFileWork()
	}
	return p
}

func (a *app) cancelRelatedFile() {
	if p := a.takeRelatedFileProbe(nil); p != nil && len(a.pluginPick.items) > 0 &&
		p.pickItem == &a.pluginPick.items[0] {
		if done := a.replacePluginPicker(pluginPicker{}); done != nil {
			done(-1)
		}
	}
}

func (a *app) goToRelatedFile(d *editor) {
	a.probeRelatedFile(d, vfs.StatMany)
}

func (a *app) probeRelatedFile(d *editor, stat relatedFileStat) {
	if p := a.relatedFileProbe(); p != nil && p.pickItem == nil && p.editor == d &&
		a.relatedFileCurrent(p) && a.focus == p.focus && a.picksOpened == p.pickEpoch {
		return
	}
	a.cancelRelatedFile()
	if d == nil || d.path == "" || d.preview != nil {
		a.wave2aNotice(locales.RelatedFileUnavailable)
		return
	}
	paths := relatedFileCandidates(d.path)
	if len(paths) == 0 {
		a.wave2aNotice(locales.RelatedFileUnavailable)
		return
	}
	if remote.Is(d.path) && !remote.IsConnected(d.path) {
		a.wave2aNotice(locales.RelatedFileOffline)
		return
	}
	col := a.editorColumn(d)
	if col == nil || d.unread() {
		a.wave2aNotice(locales.RelatedFileUnavailable)
		return
	}
	p := &relatedFileProbe{
		root: a.root, file: d.path, editor: d, column: col,
		focus: a.focus, pickEpoch: a.picksOpened, paths: paths, stat: stat,
	}
	relatedFileProbes.Lock()
	if relatedFileProbes.work == nil {
		relatedFileProbes.work = make(map[*app]*relatedFileWork)
	}
	work := relatedFileProbes.work[a]
	if work == nil {
		work = new(relatedFileWork)
		relatedFileProbes.work[a] = work
	}
	work.probe = p
	relatedFileProbes.active.Add(1)
	if !work.running {
		work.running = true
		bg.Go(func() { a.readRelatedFiles(work, p) })
	}
	relatedFileProbes.Unlock()
}

func (a *app) readRelatedFiles(work *relatedFileWork, p *relatedFileProbe) {
	defer recoverCrash()
	for {
		infos, err := p.stat(p.paths)
		var found []string
		for _, filename := range p.paths {
			if info := infos[filename]; info != nil && info.Mode().IsRegular() {
				found = append(found, filename)
			}
		}
		relatedFileProbes.Lock()
		next := work.probe
		if next != nil && next != p {
			p = next
			relatedFileProbes.Unlock()
			continue
		}
		work.running = false
		if next == nil {
			a.forgetRelatedFileWork()
		} else {
			a.post(func() {
				if a.relatedFileProbe() == p {
					p.result = &relatedFileResult{found, err}
				}
			})
		}
		relatedFileProbes.Unlock()
		return
	}
}

func (a *app) relatedFileCurrent(p *relatedFileProbe) bool {
	return a.root == p.root && a.activeEditor() == p.editor &&
		p.editor.path == p.file && p.editor.preview == nil &&
		a.editorColumn(p.editor) == p.column
}

// followRelatedFile releases the request or its picker as the source
// editor goes out of view.
func (a *app) followRelatedFile(c *ui.Context) {
	p := a.relatedFileProbe()
	if p == nil {
		return
	}
	if a.blurred || !a.relatedFileCurrent(p) || a.quick.open {
		a.cancelRelatedFile()
		return
	}
	if p.pickItem != nil {
		return
	}
	// A tab can be selected before its text area takes focus. Only
	// treat it as lost if this request has observed the area focused.
	focused := p.editor.vscroll.FocusWithin(c)
	if a.picksOpened != p.pickEpoch || a.focus != p.focus || p.focused && !focused {
		a.cancelRelatedFile()
		return
	}
	p.focused = focused
	if result := p.result; result != nil {
		p.result = nil
		a.presentRelatedFiles(p, result.found, result.err)
	}
}

func (a *app) presentRelatedFiles(p *relatedFileProbe, found []string, err error) {
	p.paths, p.stat = nil, nil
	switch {
	case err != nil:
		a.takeRelatedFileProbe(p)
		if remote.Is(p.file) && !remote.IsConnected(p.file) {
			a.wave2aNotice(locales.RelatedFileOffline)
		} else {
			a.wave2aNotice(locales.RelatedFileFailed)
		}
	case len(found) == 0:
		a.takeRelatedFileProbe(p)
		a.wave2aNotice(locales.RelatedFileNone)
	case len(found) == 1:
		a.takeRelatedFileProbe(p)
		a.openRelatedFile(p, found[0])
	default:
		items := make([]pickItem, len(found))
		for i, filename := range found {
			label, err := remote.Rel(p.root, filename)
			if p.root == "" || err != nil {
				label, _ = remote.Rel(remote.Dir(p.file), filename)
			}
			items[i] = pickItem{Label: label, Icon: "file-code"}
		}
		p.pickItem = &items[0]
		a.openPluginPicker(items, locales.Wave2A(locales.RelatedFilePick), func(i int) {
			if a.takeRelatedFileProbe(p) != nil && i >= 0 && i < len(found) && a.relatedFileCurrent(p) {
				a.openRelatedFile(p, found[i])
			}
		})
	}
}

func (a *app) openRelatedFile(p *relatedFileProbe, filename string) {
	if remote.Is(filename) && !remote.IsConnected(filename) {
		a.wave2aNotice(locales.RelatedFileOffline)
		return
	}
	here := a.navHere()
	col := p.column
	if col.locked {
		col = a.fileColumn()
	}
	a.openText(func() { a.openFileIn(col, col.active+1, filename, true) })
	if d := a.activeEditor(); here != nil && d != nil && sameDocumentPath(d.path, filename) {
		a.navPush(here)
	}
}
