package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/remote"
	"lidelle/internal/search"
	"lidelle/internal/vfs"
	"lidelle/internal/workspace"
	"lidelle/locales"
)

const (
	// maxSearchMatches is the most matches search finds in all the files.
	maxSearchMatches = 20000
	// Regex and remote search retain the full-text size limit.
	maxSearchBytes = 4 << 20
	// Local literal search streams files up to the paging budget.
	maxStreamSearchBytes = 1 << 30
	// searchPause is how long after typing stops a search starts.
	searchPause = 150 * time.Millisecond
	// previewBytes is how much of its line a match keeps on either side of
	// it, to show.
	previewBytes = 240
)

// searchMatch is a match of search in a file. Its offsets are of the
// file's text with its lines ended by "\n", as a document holds it.
type searchMatch struct {
	start, end int    // byte offsets in the text
	text       string // short matched text used for the replacement preview
	line, col  int    // where it starts: its line, and runes into it, from 0
	longRunes  int    // rune count and digest when the matched text exceeds the preview budget
	digest     [sha256.Size]byte
	// pre, hit and post are its line before it, the part of it on its
	// line, and the line after it, as far as they show.
	pre, hit, post string
}

func (m *searchMatch) captureText(b []byte) {
	if len(b) <= 2*previewBytes {
		m.text = string(b)
		return
	}
	m.longRunes = utf8.RuneCount(b)
	m.digest = sha256.Sum256(b)
}

func (m searchMatch) sameText(b []byte) bool {
	if m.longRunes != 0 {
		return len(b) == m.end-m.start && sha256.Sum256(b) == m.digest
	}
	return string(b) == m.text
}

// searchFile is a file search found matches in.
type searchFile struct {
	path    string // absolute
	rel     string // relative to the root, with slashes
	matches []searchMatch
	request uint64
}

// searchRow is a row of the results: a file's header when match is -1,
// else a match of it.
type searchRow struct{ file, match int }

// searchState is the search view of the sidebar: its query, options and
// results.
type searchState struct {
	query, with            string
	include, exclude       string
	matchCase, word, regex bool
	replacing, details     bool

	input        ui.Element
	queryControl *ui.TextInputElement
	focusQuery   bool
	list         *ui.ListElement[searchResultRow, searchResultKey]
	row          int

	// key is the query and options the results are of, or that a search
	// waits to start for; typedAt is when they changed, and waiting is set
	// until the search starts.
	key     string
	typedAt time.Time
	waiting bool
	// re finds the matches of the results, nil for none; gen counts the
	// searches, so that what an old one finds is dropped, and cancel stops
	// the one under way.
	re      *regexp.Regexp
	fold    foldQuery
	gen     int
	ctx     context.Context
	cancel  context.CancelFunc
	running bool
	err     string
	files   []*searchFile // by rel
	count   int           // the matches of files
	stopped bool          // the search stopped at maxSearchMatches
	// includes and excludes are the globs of the files to include and to
	// exclude the results are of.
	includes, excludes workspace.Globs
	linkRead           bg.Refresher[folderKey]
	directoryLinks     []string // possible links in the current file index
	linkPaths          *workspace.LinkedSearchPaths
	// seen is the version of each open document's text the results are
	// of, which a document edited searches again.
	seen    map[string]uint64
	request uint64
	latest  map[string]uint64 // newest partial search for each path in this query
	// watched are the folders of results watched for changes, which the
	// tree does not watch unless they are open in it.
	watched map[string]bool

	collapsed map[string]bool // the files folded, by rel
	// unfolded is when each file unfolded last did, by rel, whose matches
	// fade in.
	unfolded map[string]time.Time
	rows     []searchRow
	// version counts the changes of files and collapsed, and rowsOf is the
	// version rows were made for.
	version, rowsOf int
}

func (a *app) searchFollowsSymlinks() bool {
	return !remote.Is(a.root) && a.prefs().SearchFollowSymlinks
}

// searchKey is what a search's results depend on: the query, options and
// files it looks in.
func (s *searchState) searchKey(followSymlinks bool) string {
	return fmt.Sprintf("%v|%v|%v|%v|%s|%s|%s", s.matchCase, s.word, s.regex, followSymlinks, s.include, s.exclude, s.query)
}

// changed says the results changed, so their rows are made again.
func (s *searchState) changed() { s.version++ }

// showSearch shows search in the sidebar, with the keyboard in its query,
// which becomes the selection's text when it is on one line, and selects
// the query so typing or pasting replaces it.
func (a *app) showSearch(replace bool) {
	s := &a.inFiles
	if d := a.activeEditor(); d != nil {
		snap := d.buf.Snapshot()
		if d.paged != nil {
			snap = d.pagedView().buf.Snapshot()
		}
		if from, to := min(d.sel[0], d.sel[1]), max(d.sel[0], d.sel[1]); from != to && to-from < 200 {
			if text := snap.Slice(from, min(to, snap.Len())); !strings.Contains(text, "\n") && len(text) < 200 {
				s.query = text
			}
		}
	}
	s.replacing = s.replacing || replace
	a.window.SidebarClosed, a.window.SidebarView = false, "search"
	a.settings.Changed()
	if s.input.Valid() && s.queryControl != nil {
		s.input.Focus()
		s.queryControl.SetTextSelection(0, utf8.RuneCountInString(s.query))
	} else {
		s.focusQuery = true
	}
	a.changed()
}

// searchInFolder shows search with its files to include set to a folder,
// rel to the root, and searches it again for the query.
func (a *app) searchInFolder(rel string) {
	s := &a.inFiles
	s.include, s.details = "/"+rel+"/**", true
	a.showSearch(false)
	if s.query != "" {
		a.startSearch()
	}
}

// resetSearch forgets the results, as for another folder, keeping the
// query to search it again.
func (a *app) resetSearch() {
	s := &a.inFiles
	if s.cancel != nil {
		s.cancel()
	}
	s.ctx, s.cancel = nil, nil
	s.gen++
	s.key, s.re, s.files, s.count, s.running, s.stopped, s.err = "", nil, nil, 0, false, false, ""
	s.seen, s.watched = nil, nil
	s.latest, s.request = nil, 0
	s.directoryLinks, s.linkPaths = nil, nil
	s.linkRead.Invalidate()
	s.changed()
}

// startSearch searches the files of the index for the query, in the
// background, dropping the results of the last search.
func (a *app) startSearch() {
	s := &a.inFiles
	followSymlinks := a.searchFollowsSymlinks()
	s.key, s.waiting = s.searchKey(followSymlinks), false
	if s.cancel != nil {
		s.cancel()
	}
	s.ctx, s.cancel = nil, nil
	s.gen++
	s.re, s.files, s.count, s.running, s.stopped, s.err = nil, nil, 0, false, false, ""
	s.latest, s.request = nil, 0
	s.linkPaths = nil
	s.changed()
	if s.query == "" || a.root == "" {
		return
	}
	re, err := compileQuery(s.query, s.matchCase, s.word, s.regex)
	if err != nil {
		s.err = locales.FindInvalid()
		return
	}
	if a.index == nil {
		a.indexRead.Invalidate()
	}
	a.refreshIndex()
	if a.index == nil {
		// Once the files are listed.
		s.waiting, s.running = true, true
		return
	}
	if followSymlinks && (s.linkRead.Stale() || s.linkRead.Running()) {
		a.refreshSearchLinks()
		s.waiting, s.running = true, true
		return
	}
	s.fold = foldQueryOf(s.query, s.matchCase, s.word, s.regex)
	s.includes, s.excludes = workspace.ParseGlobs(s.include), workspace.ParseGlobs(s.exclude)
	ctx, cancel := context.WithCancel(context.Background())
	s.ctx, s.cancel, s.running = ctx, cancel, true
	if followSymlinks && len(s.directoryLinks) > 0 {
		root, indexed, candidates := a.root, a.index, s.directoryLinks
		gen, includes, excludes := s.gen, s.includes, s.excludes
		bg.Go(func() {
			defer recoverCrash()
			paths := workspace.SearchFollowingDirectoryLinks(root, indexed, candidates, includes, excludes, func() bool { return ctx.Err() != nil })
			if ctx.Err() != nil {
				return
			}
			a.post(func() {
				if s.gen == gen && ctx.Err() == nil {
					s.linkPaths = paths
					a.runFullSearch(re)
				}
			})
		})
		return
	}
	a.runFullSearch(re)
}

// refreshSearchLinks discovers link candidates once for a file index,
// when a search first needs them.
func (a *app) refreshSearchLinks() {
	s := &a.inFiles
	key := a.folderKey()
	if !s.linkRead.Start(key) {
		return
	}
	indexed := a.index
	bg.Go(func() {
		defer recoverCrash()
		links := workspace.DirectoryLinkCandidates(key.root, indexed)
		a.post(func() {
			if s.linkRead.Done(key) && a.folderKey() == key {
				s.directoryLinks = links
			}
		})
	})
}

func (a *app) runFullSearch(re *regexp.Regexp) {
	s := &a.inFiles
	s.re, s.seen = re, make(map[string]uint64)
	for _, d := range a.docs {
		if d.path != "" && !d.unread() {
			s.seen[d.path] = searchRevision(d)
		}
	}
	sources := newSearchSources()
	for rel, d := range a.searchDocuments() {
		if !d.unread() && d.dirty() {
			sources.add(rel, d)
		}
	}
	if s.linkPaths != nil {
		a.runSearch(s.ctx, s.gen, re, s.fold, s.linkPaths.Files, sources, false)
		return
	}
	var rels []string
	for _, rel := range a.index {
		if s.wants(rel) {
			rels = append(rels, rel)
		}
	}
	a.runSearch(s.ctx, s.gen, re, s.fold, rels, sources, false)
}

// wants reports whether search looks in a file, by the files to include
// and to exclude.
func (s *searchState) wants(rel string) bool {
	return (len(s.includes) == 0 || s.includes.Match(rel)) && !s.excludes.Match(rel)
}

// relOf returns a path relative to the root, with slashes, false for a
// path outside it.
func (a *app) relOf(path string) (string, bool) {
	if a.root == "" || path == a.root || !remote.Contains(a.root, path) {
		return "", false
	}
	rel, err := remote.Rel(a.root, path)
	if err != nil {
		return "", false
	}
	return rel, true
}

// searchRel uses the relative path chosen for the results, even when an
// editor or a file watch reaches it through another directory path.
func (a *app) searchRel(path string) (string, bool) {
	rel, ok := a.relOf(path)
	if ok && a.inFiles.linkPaths != nil {
		return a.inFiles.linkPaths.ResultPath(rel)
	}
	return rel, ok
}

func (a *app) searchDocuments() map[string]*document {
	docs := make(map[string]*document)
	for _, d := range a.docs {
		rel, ok := a.searchRel(d.path)
		if !ok {
			continue
		}
		// Use the edited buffer first. If both paths have edits,
		// prefer the open buffer at the path shown in the results.
		old := docs[rel]
		switch {
		case old == nil, old.unread() && !d.unread():
			docs[rel] = d
		case old.unread() != d.unread():
		case d.dirty() && !old.dirty(), d.dirty() == old.dirty() && d.path == remote.Join(a.root, rel):
			docs[rel] = d
		}
	}
	return docs
}

// runSearch looks for a query in the files rels, using captured text for
// those open, several at a time, and hands what it finds to the main
// thread as it goes. A search again of a few files, partial, gives each
// file it looked in, matches or not, which replace those of the results.
func (a *app) runSearch(ctx context.Context, gen int, re *regexp.Regexp, fold foldQuery, rels []string, sources searchSources, partial bool) {
	root := a.root
	s := &a.inFiles
	var request uint64
	if partial {
		s.request++
		request = s.request
		if s.latest == nil {
			s.latest = make(map[string]uint64)
		}
		for _, rel := range rels {
			s.latest[rel] = request
		}
	}
	if remote.Is(root) {
		var pre *grepQuery
		if !partial {
			pre = &grepQuery{s.query, s.matchCase, s.regex}
		}
		go a.searchRemote(ctx, gen, root, re, fold, rels, sources.texts, partial, request, pre)
		return
	}
	literal, stream := search.CompileLiteral(s.query, s.matchCase, s.word)
	stream = stream && !s.regex
	textQuery := searchTextQuery{re: re, fold: fold}
	if s.regex && !partial {
		textQuery.required = search.RequiredLiteral(re)
	}
	bg.Go(func() {
		defer recoverCrash()
		var (
			mu    sync.Mutex
			batch []*searchFile
			found atomic.Int64
			next  atomic.Int64
			wg    sync.WaitGroup
		)
		flush := func(done bool) {
			mu.Lock()
			b := batch
			batch = nil
			mu.Unlock()
			stopped := found.Load() >= maxSearchMatches
			if len(b) > 0 || done {
				a.post(func() { a.takeResults(gen, b, done && !partial, stopped) })
			}
		}
		for range max(1, min(runtime.GOMAXPROCS(0), 8, len(rels))) {
			wg.Go(func() {
				defer recoverCrash()
				for ctx.Err() == nil {
					i := int(next.Add(1) - 1)
					if i >= len(rels) {
						return
					}
					limit := maxSearchMatches - int(found.Load())
					if limit <= 0 && !partial {
						return
					}
					rel := rels[i]
					var f *searchFile
					if stream {
						f = streamSearchFile(ctx, root, rel, sources, literal, max(limit, 1), partial)
					} else if sources.pages[rel] == nil {
						f = textQuery.file(root, rel, sources.texts, max(limit, 1), partial)
					} else if partial {
						f = &searchFile{path: remote.Join(root, rel), rel: rel}
					}
					if f == nil {
						continue
					}
					f.request = request
					found.Add(int64(len(f.matches)))
					mu.Lock()
					batch = append(batch, f)
					mu.Unlock()
				}
			})
		}
		done := make(chan struct{})
		go func() { wg.Wait(); close(done) }()
		tick := time.NewTicker(60 * time.Millisecond)
		defer tick.Stop()
		for {
			select {
			case <-tick.C:
				flush(false)
				continue
			case <-done:
			}
			break
		}
		flush(true)
	})
}

// searchFileText finds re in a file, or in its text in texts: nil when
// it finds nothing, unless partial, or when it cannot read the file, as
// one too large or binary. fold, when it is of a query, finds its
// matches as re does, quicker. It may run on any goroutine.
func searchFileText(root, rel string, texts map[string]string, re *regexp.Regexp, fold foldQuery, limit int, partial bool) *searchFile {
	return (searchTextQuery{re: re, fold: fold}).file(root, rel, texts, limit, partial)
}

type searchTextQuery struct {
	re       *regexp.Regexp
	fold     foldQuery
	required search.Literal
}

func (q searchTextQuery) file(root, rel string, texts map[string]string, limit int, partial bool) *searchFile {
	path := remote.Join(root, rel)
	var matches []searchMatch
	if text, ok := texts[rel]; ok {
		locs, folded := foldMatches(q.fold, text, limit)
		if !folded {
			locs = q.re.FindAllStringIndex(text, limit)
		}
		matches = matchesAt(text, locs, stringMatchText)
	} else if !remote.Is(path) {
		buf := searchTextBuffers.Get().(*[]byte)
		defer searchTextBuffers.Put(buf)
		if data, ok := readSearchText(path, buf); ok && q.required.MayMatch(data) {
			locs, folded := foldMatches(q.fold, data, limit)
			if !folded {
				locs = q.re.FindAllIndex(data, limit)
			}
			matches = matchesAt(data, locs, byteMatchText)
		}
	}
	if len(matches) == 0 && !partial {
		return nil
	}
	return &searchFile{path: path, rel: rel, matches: matches}
}

var searchTextBuffers = sync.Pool{New: func() any { return new([]byte) }}

// readSearchText reads a file's text, its lines ended by "\n", false for
// a file too large, binary, or not to be read. It opens the file once and
// asks the open file for its size, which costs half the system calls of
// a stat by path then a read: most of a search's time.
func readSearchText(path string, buf *[]byte) ([]byte, bool) {
	// Not to wait on a FIFO, which the index may list through a link.
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > maxSearchBytes {
		return nil, false
	}
	const maxPooledBytes = 512 << 10
	size := int(info.Size())
	var data []byte
	if size <= maxPooledBytes {
		if cap(*buf) < size {
			*buf = make([]byte, min(maxPooledBytes, max(size, 2*cap(*buf))))
		}
		data = (*buf)[:size]
	} else {
		data = make([]byte, size)
	}
	n, err := io.ReadFull(f, data)
	if err != nil && err != io.ErrUnexpectedEOF {
		return nil, false
	}
	data = bytes.TrimPrefix(data[:n], []byte("\xef\xbb\xbf"))
	if isBinary(data) {
		return nil, false
	}
	return search.NormalizeEOL(data, false), true
}

// foldQuery is a query ignoring case, which finds its matches without
// regular expressions where it can: Go's ignoring case find no text
// quickly, and most of the files hold no match.
type foldQuery struct {
	needle string // in lower case; "" for a query that does not fold
	words  bool   // whole words, which it leaves to the expression
}

// foldQueryOf returns the foldQuery of a query, of none but one ignoring
// case of ASCII text alone, which folds so simply.
func foldQueryOf(query string, matchCase, word, regex bool) foldQuery {
	if matchCase || regex || query == "" {
		return foldQuery{}
	}
	for i := range len(query) {
		if query[i] >= utf8.RuneSelf {
			return foldQuery{}
		}
	}
	return foldQuery{strings.ToLower(query), word}
}

// foldBufs are buffers for texts in lower case, one a goroutine at a time.
var foldBufs = sync.Pool{New: func() any { return new([]byte) }}

type searchText interface{ string | []byte }

// foldMatches finds up to limit matches of q in text, as its expression
// does: true when it found them, false when the expression must, as for
// whole words, or for a text with the runes beyond ASCII that fold to
// ASCII letters. A text without q's needle has no matches.
func foldMatches[T searchText](q foldQuery, text T, limit int) ([][]int, bool) {
	fold := q.needle
	if fold == "" {
		return nil, false
	}
	// The Kelvin sign and the long s fold to k and s, as (?i) folds them.
	if strings.ContainsAny(fold, "ks") && hasExtraFoldRunes(text) {
		return nil, false
	}
	bp := foldBufs.Get().(*[]byte)
	defer foldBufs.Put(bp)
	lower := append((*bp)[:0], text...)
	for i, b := range lower {
		if 'A' <= b && b <= 'Z' {
			lower[i] = b + 'a' - 'A'
		}
	}
	if cap(lower) <= 128<<10 {
		*bp = lower
	}
	needle := []byte(fold)
	if !bytes.Contains(lower, needle) {
		return nil, true
	}
	if q.words {
		return nil, false
	}
	var locs [][]int
	for at := 0; len(locs) < limit || limit < 0; {
		i := bytes.Index(lower[at:], needle)
		if i < 0 {
			break
		}
		locs = append(locs, []int{at + i, at + i + len(needle)})
		at += i + len(needle)
	}
	return locs, true
}

func hasExtraFoldRunes[T searchText](text T) bool {
	const extra = "Kſ"
	if s, ok := any(text).(string); ok {
		return strings.ContainsAny(s, extra)
	}
	return bytes.ContainsAny([]byte(text), extra)
}

type matchText[T searchText] struct {
	countLines, lastLF, nextLF, runeCount func(T) int
	preview                               func(T) string
}

var stringMatchText = matchText[string]{
	countLines: func(s string) int { return strings.Count(s, "\n") },
	lastLF:     func(s string) int { return strings.LastIndexByte(s, '\n') },
	nextLF:     func(s string) int { return strings.IndexByte(s, '\n') },
	runeCount:  utf8.RuneCountInString,
	preview:    strings.Clone,
}

var byteMatchText = matchText[[]byte]{
	countLines: func(b []byte) int { return bytes.Count(b, []byte{'\n'}) },
	lastLF:     func(b []byte) int { return bytes.LastIndexByte(b, '\n') },
	nextLF:     func(b []byte) int { return bytes.IndexByte(b, '\n') },
	runeCount:  utf8.RuneCount,
	preview:    func(b []byte) string { return string(b) },
}

// matchesAt are the matches of text at locs, the byte offsets of their
// starts and ends, in order, with what shows of their lines.
func matchesAt[T searchText](text T, locs [][]int, scan matchText[T]) []searchMatch {
	var out []searchMatch
	line, lineStart, at := 0, 0, 0 // the line of byte at, and where it starts
	for _, m := range locs {
		if m[0] == m[1] {
			continue // empty matches, as of ^ or a*
		}
		if n := scan.countLines(text[at:m[0]]); n > 0 {
			line += n
			lineStart = at + scan.lastLF(text[at:m[0]]) + 1
		}
		at = m[0]
		lineEnd := len(text)
		if i := scan.nextLF(text[m[0]:]); i >= 0 {
			lineEnd = m[0] + i
		}
		hitEnd := min(m[1], lineEnd)
		from := runeStart(text, max(lineStart, m[0]-previewBytes))
		to := runeStart(text, min(lineEnd, hitEnd+previewBytes))
		match := searchMatch{
			start: m[0], end: m[1],
			line: line, col: scan.runeCount(text[lineStart:m[0]]),
			pre:  scan.preview(text[from:m[0]]),
			hit:  scan.preview(text[m[0]:runeStart(text, min(hitEnd, m[0]+previewBytes))]),
			post: scan.preview(text[hitEnd:to]),
		}
		match.captureText([]byte(text[m[0]:m[1]]))
		out = append(out, match)
	}
	return out
}

// runeStart moves i back to the start of the rune it is in.
func runeStart[T searchText](s T, i int) int {
	for i > 0 && i < len(s) && !utf8.RuneStart(s[i]) {
		i--
	}
	return i
}

// takeResults takes the files a search found in the background, unless
// another search started since.
func (a *app) takeResults(gen int, files []*searchFile, done, stopped bool) {
	s := &a.inFiles
	if gen != s.gen {
		return
	}
	for _, f := range files {
		if f.request != s.latest[f.rel] {
			continue
		}
		i, ok := slices.BinarySearchFunc(s.files, f.rel, func(e *searchFile, rel string) int { return strings.Compare(e.rel, rel) })
		if ok {
			s.count -= len(s.files[i].matches)
		}
		// The files searched at once may find more than all may.
		if room := max(maxSearchMatches-s.count, 0); len(f.matches) > room {
			f.matches, stopped = f.matches[:room], true
		}
		switch {
		case ok:
			if len(f.matches) == 0 {
				s.files = slices.Delete(s.files, i, i+1)
			} else {
				s.files[i] = f
			}
		case len(f.matches) > 0:
			s.files = slices.Insert(s.files, i, f)
		}
		if len(f.matches) > 0 {
			a.watchResult(f.path)
		}
		s.count += len(f.matches)
	}
	s.stopped = s.stopped || stopped
	if done {
		s.running = false
	}
	s.changed()
}

// maxSearchWatched is the most folders of results watched for changes:
// each takes a file descriptor or more.
const maxSearchWatched = 256

// watchResult watches the folder of a file of the results, so that the
// results follow it as it changes on disk.
func (a *app) watchResult(path string) {
	s := &a.inFiles
	dir := remote.Dir(path)
	if a.tree == nil || s.watched[dir] || len(s.watched) >= maxSearchWatched {
		return
	}
	if s.watched == nil {
		s.watched = map[string]bool{}
	}
	s.watched[dir] = true
	a.tree.Watch(path)
}

// searchAgain searches a few files again, as they changed on disk or in
// the editor, keeping the rest of the results.
func (a *app) searchAgain(paths []string) {
	s := &a.inFiles
	if len(paths) == 0 || s.re == nil || a.root == "" {
		return
	}
	docs := a.searchDocuments()
	sources := newSearchSources()
	var rels []string
	for _, p := range paths {
		rel, ok := a.searchRel(p)
		if !ok || !s.wants(rel) || slices.Contains(rels, rel) {
			continue
		}
		if s.linkPaths == nil {
			_, shown := slices.BinarySearchFunc(s.files, rel, func(e *searchFile, rel string) int { return strings.Compare(e.rel, rel) })
			if !shown && !slices.Contains(a.index, rel) {
				continue // a file search does not look in
			}
		}
		if d := docs[rel]; d != nil && !d.unread() {
			sources.add(rel, d)
		}
		rels = append(rels, rel)
	}
	if len(rels) > 0 {
		a.runSearch(s.ctx, s.gen, s.re, s.fold, rels, sources, true)
	}
}

// searchTick searches the open documents edited since again, and starts
// a search once typing pauses. It runs once a frame.
func (a *app) searchTick() {
	s := &a.inFiles
	if s.waiting && time.Since(s.typedAt) >= searchPause {
		a.startSearch()
	}
	if s.re == nil || s.running {
		return
	}
	var edited []string
	for _, d := range a.docs {
		if d.path == "" || d.unread() {
			continue
		}
		v := searchRevision(d)
		if old, ok := s.seen[d.path]; !ok || old != v {
			s.seen[d.path] = v
			if ok {
				edited = append(edited, d.path)
			}
		}
	}
	a.searchAgain(edited)
}

// searchRows are the rows of the results: each file's header, and its
// matches unless it is folded.
func (a *app) searchRows() []searchRow {
	s := &a.inFiles
	if s.rowsOf == s.version && s.rows != nil {
		return s.rows
	}
	// Anew rather than over the last: the list's functions of the last
	// frame may still read those.
	var rows []searchRow
	for i, f := range s.files {
		rows = append(rows, searchRow{i, -1})
		if s.collapsed[f.rel] {
			continue
		}
		for j := range f.matches {
			rows = append(rows, searchRow{i, j})
		}
	}
	s.rows, s.rowsOf = rows, s.version
	return rows
}

// openMatch shows a match in the editor, selected: in the column's
// preview tab, the keyboard staying in the results, or with keep in a tab
// of its own with the keyboard.
func (a *app) openMatch(f *searchFile, m searchMatch, keep bool) {
	path := f.path
	if a.inFiles.linkPaths != nil {
		if d := a.searchDocuments()[f.rel]; d != nil {
			path = d.path
		}
	}
	// The match is in the text, whatever markdownPreview says.
	a.openText(func() {
		if keep {
			a.openFile(path, true)
		} else {
			a.previewFile(path)
		}
	})
	a.selectMatch(path, m)
}

// selectMatch selects a match in the editor shown, when it has its file.
func (a *app) selectMatch(path string, m searchMatch) {
	d := a.activeEditor()
	if d == nil || d.path != path {
		return
	}
	if d.preview != nil {
		// The match is in the text.
		a.setPreview(d, false)
	}
	d.selectMatch(m)
}

func (d *editor) selectMatch(m searchMatch) {
	if d.unread() {
		d.loadedTarget = func(ed *editor) { ed.selectMatch(m) }
		return
	}
	if d.paged != nil {
		if err := d.selectNormalizedMatch(m.start, m.end); err == nil {
			d.lightLanding()
		}
		return
	}
	snap := d.buf.Snapshot()
	if m.line >= snap.LineCount() {
		return
	}
	s, e := snap.LineRange(m.line)
	start := min(s+m.col, e)
	n := m.longRunes
	if n == 0 {
		n = utf8.RuneCountInString(m.text)
	}
	d.selectRange(start, min(start+n, snap.Len()), true)
	d.lightLanding()
}

// replacement is a match of a file's text and what replaces it, by byte
// offsets.
type replacement struct {
	start, end int
	with       string
}

// replacementsIn finds the matches of re in text, and what replaces each
// by the template tmpl: all of them, or with only, the one match that is
// where only was found with its text, if it still is.
func replacementsIn(text string, re *regexp.Regexp, tmpl string, only *searchMatch) []replacement {
	var out []replacement
	for _, m := range re.FindAllStringSubmatchIndex(text, -1) {
		if m[0] == m[1] {
			continue
		}
		if only != nil && (m[0] != only.start || !only.sameText([]byte(text[m[0]:m[1]]))) {
			continue
		}
		out = append(out, replacement{m[0], m[1], string(re.ExpandString(nil, tmpl, text, m))})
	}
	return out
}

// replaceText makes the replacements in text.
func replaceText(text string, rs []replacement) string {
	var b strings.Builder
	at := 0
	for _, r := range rs {
		b.WriteString(text[at:r.start])
		b.WriteString(r.with)
		at = r.end
	}
	b.WriteString(text[at:])
	return b.String()
}

// replaceInFile makes the replacements of re in a file not open,
// keeping its line endings and its mode, and returns how many it made.
// It may run on any goroutine.
func replaceInFile(path string, re *regexp.Regexp, tmpl string, only *searchMatch) (int, error) {
	data, err := vfs.ReadFile(path)
	if err != nil || isBinary(data) {
		return 0, err
	}
	bom := bytes.HasPrefix(data, []byte("\xef\xbb\xbf"))
	if bom {
		data = data[3:]
	}
	crlf := bytes.Contains(data, []byte("\r\n"))
	if crlf {
		data = bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n"))
	}
	text := string(data)
	rs := replacementsIn(text, re, tmpl, only)
	if len(rs) == 0 {
		return 0, nil
	}
	text = replaceText(text, rs)
	if crlf {
		text = strings.ReplaceAll(text, "\n", "\r\n")
	}
	if bom {
		text = "\xef\xbb\xbf" + text
	}
	_, err = vfs.WriteFile(path, []byte(text), 0o644)
	return len(rs), err
}

// replaceInDoc makes the replacements of re in an open document, as one
// step of its undo, and returns how many it made.
func replaceInDoc(doc *document, re *regexp.Regexp, tmpl string, only *searchMatch) int {
	ed := doc.main()
	if ed == nil {
		return 0
	}
	text := doc.buf.String()
	rs := replacementsIn(text, re, tmpl, only)
	switch {
	case len(rs) == 0:
		return 0
	case len(rs) > 500:
		ed.edit(ed.sel, textEdit{0, doc.buf.Len(), replaceText(text, rs)})
		return len(rs)
	}
	edits := make([]textEdit, len(rs))
	runes, at := 0, 0 // the rune offset of byte at
	for i, r := range rs {
		runes += utf8.RuneCountInString(text[at:r.start])
		start := runes
		runes += utf8.RuneCountInString(text[r.start:r.end])
		at = r.end
		edits[i] = textEdit{start, runes, r.with}
	}
	ed.edit(ed.sel, edits...)
	return len(rs)
}

// replaceMatches replaces the matches of the results in files, or with
// only, that one match of the one file. Open documents change as a step
// of undo; the other files are written in the background.
func (a *app) replaceMatches(files []*searchFile, only *searchMatch) {
	s := &a.inFiles
	re, err := compileQuery(s.query, s.matchCase, s.word, s.regex)
	if err != nil || s.query == "" {
		return
	}
	tmpl := replaceTemplate(s.with, s.regex)
	literal, stream := search.CompileLiteral(s.query, s.matchCase, s.word)
	stream = stream && !s.regex
	with := s.with
	docs := a.searchDocuments()
	n, changed := 0, 0
	var closed []string
	var opened []pagedReplacement
	for _, f := range files {
		if d := docs[f.rel]; d != nil {
			if d.paged != nil {
				if !stream {
					a.fail("%s", locales.FindFullBuffer())
				} else if ed := d.main(); ed != nil {
					if err := ed.flushPagedEdit(); err != nil {
						a.fail("%s", err.Error())
					} else {
						opened = append(opened, pagedReplacement{path: d.path, id: d.id, model: d.paged})
					}
				}
				continue
			}
			if k := replaceInDoc(d, re, tmpl, only); k > 0 {
				n += k
				changed++
			}
			continue
		}
		closed = append(closed, f.path)
	}
	if len(closed) == 0 && len(opened) == 0 {
		a.toldReplaced(n, changed, only != nil)
		return
	}
	bg.Go(func() {
		var failed []string
		record := func(path string, err error) {
			if err != nil {
				failed = append(failed, fmt.Sprintf("%s: %v", filepath.Base(path), err))
			}
		}
		for i := range opened {
			job := &opened[i]
			var scanErr error
			job.edits, job.version, scanErr = collectPagedReplacements(job.model, literal, with, only)
			record(job.path, scanErr)
		}
		for _, path := range closed {
			k, err := replaceSearchFile(path, re, tmpl, literal, stream, with, only)
			record(path, err)
			if k > 0 {
				n += k
				changed++
			}
		}
		a.post(func() {
			for _, job := range opened {
				k, err := a.applyPagedReplacement(job)
				record(job.path, err)
				if k > 0 {
					n += k
					changed++
				}
			}
			for _, msg := range failed {
				a.fail("%s", locales.FailReplaceIn(msg))
			}
			a.searchAgain(closed)
			a.toldReplaced(n, changed, only != nil)
		})
	})
}

// toldReplaced says how many matches a replacement replaced, or that
// the one match asked for is gone.
func (a *app) toldReplaced(n, files int, one bool) {
	switch {
	case one && n == 0:
		a.fail("%s", locales.SearchMatchChanged())
	case one:
	case n == 0:
		a.fail("%s", locales.SearchNothingToReplace())
	default:
		a.tell(note{message: locales.SearchReplacedIn(n, files)})
	}
}

// replaceAllInFiles asks, then replaces every match of the results.
func (a *app) replaceAllInFiles() {
	s := &a.inFiles
	if s.count == 0 || s.running {
		return
	}
	files := slices.Clone(s.files)
	docs := a.searchDocuments()
	closed := 0
	for _, f := range files {
		if docs[f.rel] == nil {
			closed++
		}
	}
	with := s.with
	if with == "" {
		with = locales.SearchWithNothing()
	} else {
		with = "“" + with + "”"
	}
	msg := locales.SearchEachOpenFile()
	if closed > 0 {
		msg = locales.SearchClosedWritten(closed)
	}
	a.present(&confirm{
		title:   locales.SearchReplaceQuestion(s.count, len(files), with),
		message: msg, ok: locales.FindReplaceAll(), danger: closed > 0,
		run: func() { a.replaceMatches(files, nil) },
	})
}

// searchView is the search form and the virtualized result list.
func (a *app) searchView() {
	p := a.pal
	s := &a.inFiles
	ui.Watch(func() string {
		a.uiChanges()
		return s.searchKey(a.searchFollowsSymlinks())
	}, func(key, _ string) {
		if key != s.key {
			s.key, s.typedAt, s.waiting = key, time.Now(), true
			bg.AfterFunc(searchPause, a.invalidate)
		}
	})
	ui.Show(func() bool {
		a.uiChanges()
		return s.query != "" && (s.running || s.waiting)
	}, func() {
		ui.ProgressBar(-1).Key("search-activity").Style(style.Height(2), style.Radius(0)).Label(locales.SearchSearching())
	}, func() { ui.Box().Key("search-activity").Style(style.Height(2)) })
	ui.Column().Style(style.Padding(0, 12, 6, 6), style.Gap(5)).Children(func() {
		ui.Row().Style(style.Gap(2), style.Align(style.Stretch)).Children(func() {
			b := ui.ButtonBase().Key("toggle-replace").Style(style.Width(18), style.Radius(4), style.Justify(style.Center), style.Align(style.Center),
				style.Hover(style.Background(p.hover)), hoverFade).
				Label(locales.SearchToggleReplace()).Tooltip(a.withKey(locales.SearchToggleReplace(), "edit.replaceInFiles"))
			replacing := func() bool { a.uiChanges(); return s.replacing }
			b.Children(func() {
				ui.DynamicOn(replacing, func(open bool) {
					chevron(open).Style(style.FontSize(13), style.TextColor(p.muted))
				})
			}).OnClick(func() { s.replacing = !s.replacing; a.changed() })
			ui.Column().Style(style.Grow(1), style.MinWidth(0), style.Gap(5)).Children(func() {
				in := a.searchField("search-query", &s.query, locales.CmdViewSearch(), &s.input, func() {
					a.optionToggle(iconCase(), locales.FindMatchCase(), &s.matchCase)
					a.optionToggle(iconWord(), locales.FindWholeWord(), &s.word)
					a.optionToggle(iconRegex(), locales.FindRegex(), &s.regex)
				})
				s.queryControl = in
				in.OnSubmit(func() { a.startSearch(); a.changed() })
				in.Element.OnKey(func(k ui.KeyEvent) bool {
					switch {
					case k.Mods == ui.Shift && k.Key == ui.KeyEnter:
						a.searchStepBack()
						a.changed()
					case k.Mods == 0 && k.Key == ui.KeyDown && len(s.files) > 0:
						s.row = firstMatchRow(a.searchRows())
						if s.row >= 0 && s.list != nil {
							s.list.Focus()
							s.list.ScrollTo(s.row, 0)
							a.previewRow()
						}
						a.changed()
					default:
						return false
					}
					return true
				})
				if s.focusQuery {
					s.focusQuery = false
					in.Element.AutoFocus()
					in.SetTextSelection(0, utf8.RuneCountInString(s.query))
				}
				ui.Show(replacing, func() {
					with := a.searchField("search-with", &s.with, locales.FindReplace(), nil, func() {
						a.smallButton(iconReplaceAll(), locales.FindReplaceAll()).Disabled(func() bool {
							a.uiChanges()
							return s.count == 0 || s.running
						}).OnClick(func() { a.post(a.replaceAllInFiles) })
					})
					with.OnSubmit(func() { a.replaceAllInFiles(); a.changed() })
				})
			})
		})
		ui.Row().Style(style.Gap(6), style.Align(style.Center), style.Padding(0, 0, 0, 20)).Children(func() {
			a.searchSummary()
			a.optionToggle(iconMore(), locales.SearchToggleDetails(), &s.details).Style(style.Width(22), style.Height(18))
		})
		ui.Show(func() bool { a.uiChanges(); return s.details }, func() {
			ui.Column().Style(style.Gap(4), style.Padding(0, 0, 0, 20)).Children(func() {
				ui.Text(locales.SearchFilesInclude()).Style(style.FontSize(11), style.TextColor(p.muted))
				a.searchField("search-include", &s.include, locales.SearchIncludeExample(), nil, nil).OnSubmit(func() {
					a.startSearch()
					a.changed()
				})
				ui.Text(locales.SearchFilesExclude()).Style(style.FontSize(11), style.TextColor(p.muted), style.Margin(2, 0, 0, 0))
				a.searchField("search-exclude", &s.exclude, locales.SearchExcludeExample(), nil, nil).OnSubmit(func() {
					a.startSearch()
					a.changed()
				})
			})
		})
	})
	a.searchResults()
}

// bindSidebarText keeps a model value and an input signal in sync.
func (a *app) bindSidebarText(value *string) *ui.Signal[string] {
	text := ui.NewSignal(*value)
	ui.Watch(text.Get, func(v, _ string) {
		if *value != v {
			*value = v
			a.changed()
		}
	})
	ui.Watch(func() string {
		a.uiChanges()
		return *value
	}, func(v, _ string) { text.Set(v) })
	return text
}

// searchField builds a search input with optional trailing controls.
func (a *app) searchField(key string, value *string, placeholder string, bind *ui.Element, after func()) *ui.TextInputElement {
	p := a.pal
	var in *ui.TextInputElement
	field := ui.Row().Style(style.Height(26), style.Padding(0, 4, 0, 8), style.Gap(2), style.Align(style.Center), style.Radius(5), style.Background(p.editor), style.BorderWidth(1), style.BorderColor(p.border), fieldFocus)
	field.Children(func() {
		in = ui.TextInputBase(a.bindSidebarText(value)).Placeholder(placeholder)
		el := a.textKeys(in.Element.Key(key)).Style(style.Grow(1), style.MinWidth(0), style.FontSize(12.5)).Label(placeholder)
		if bind != nil {
			el.Ref(bind)
		}
		if after != nil {
			after()
		}
	})
	field.Style(style.BorderColor(func() style.Color {
		if in.Element.Focused() {
			return p.accentDim
		}
		return p.border
	}))
	return in
}

// searchSummary says what the search found.
func (a *app) searchSummary() {
	p := a.pal
	s := &a.inFiles
	ui.Text(func() string {
		a.uiChanges()
		switch {
		case s.err != "":
			return s.err
		case s.query == "":
		case s.count > 0:
			msg := locales.SearchResultsIn(s.count, len(s.files))
			if s.stopped {
				msg = locales.SearchFirstResults(maxSearchMatches, len(s.files))
			}
			if s.running {
				msg += "…"
			}
			return msg
		case s.running || s.waiting:
			return locales.SearchSearchingEllipsis()
		case s.re != nil:
			if s.include != "" || s.exclude != "" {
				return locales.SearchNoResultsFiltered()
			}
			return locales.SearchNoResults()
		}
		return ""
	}).Style(style.FontSize(11.5), style.TextColor(func() style.Color {
		a.uiChanges()
		if s.err != "" {
			return p.dangerFg
		}
		return p.muted
	}), style.Grow(1), style.SingleLine(true), style.Shrink(1))
}

type searchResultRow struct {
	file  *searchFile
	match int
}

type searchResultKey struct {
	path  string
	start int
}

func (r searchResultRow) key() searchResultKey {
	start := -1
	if r.match >= 0 {
		start = r.file.matches[r.match].start
	}
	return searchResultKey{r.file.path, start}
}

func (a *app) searchResults() {
	p := a.pal
	s := &a.inFiles
	items := ui.NewMemoFunc(func() []searchResultRow {
		a.uiChanges()
		rows := a.searchRows()
		result := make([]searchResultRow, len(rows))
		for i, r := range rows {
			result[i] = searchResultRow{s.files[r.file], r.match}
		}
		return result
	}, slices.Equal)
	choice := ui.NewSignal(searchResultKey{})
	ui.Show(func() bool {
		a.uiChanges()
		return len(items.Get()) == 0 && s.query == ""
	}, a.searchHint)
	list := ui.List(items, searchResultRow.key, func(r searchResultRow, row ui.ListRow) {
		if r.match < 0 {
			a.searchHeader(r.file)
		} else {
			a.searchMatchRow(row, choice, r, r.file.matches[r.match])
		}
	}).Select(choice).Header(func(r searchResultRow) bool { return r.match < 0 }).
		RowLabel(func(r searchResultRow) string {
			if r.match >= 0 {
				m := r.file.matches[r.match]
				return strings.TrimSpace(m.pre + m.hit + m.post)
			}
			return r.file.rel
		}).OnActivate(func(r searchResultRow) {
		if r.match >= 0 {
			a.openMatch(r.file, r.file.matches[r.match], true)
			a.changed()
		}
	}).RowHeight(22).Style(style.Grow(1), style.Padding(0, 6, 8, 6))
	list.SelectionColor(p.active).SelectionTextColor(p.text)
	s.list = list
	list.Element.Key("search").OnKey(func(k ui.KeyEvent) bool {
		if k.Mods == 0 && (k.Key == ui.KeyEscape || k.Key == ui.KeyUp && s.row == firstMatchRow(a.searchRows())) {
			s.input.Focus()
			return true
		}
		return false
	})
	ui.Watch(func() searchResultKey {
		a.uiChanges()
		rows := items.Get()
		if s.row >= 0 && s.row < len(rows) {
			return rows[s.row].key()
		}
		return searchResultKey{}
	}, func(key, _ searchResultKey) { choice.Set(key) })
	ui.Watch(choice.Get, func(key, _ searchResultKey) {
		i := slices.IndexFunc(items.Peek(), func(r searchResultRow) bool { return r.key() == key })
		if s.row != i {
			s.row = i
			a.previewRow()
			a.changed()
		}
	})
	ui.OnCleanup(func() {
		if s.list == list {
			s.list = nil
			s.queryControl = nil
		}
	})
}

// searchStepBack chooses the match before the one chosen in the results,
// the last from the first or from none, and shows it in the preview tab,
// leaving the keyboard in the query. Results not of the query yet are
// searched for anew instead, as Enter does; a search under way is gone
// back through as far as it has found.
func (a *app) searchStepBack() {
	s := &a.inFiles
	rows := a.searchRows()
	if s.waiting || s.key != s.searchKey(a.searchFollowsSymlinks()) || s.re == nil && !s.running {
		a.startSearch()
		return
	}
	if firstMatchRow(rows) < 0 {
		return
	}
	i := min(s.row, len(rows))
	for {
		if i--; i < 0 {
			i = len(rows) - 1
		}
		if rows[i].match >= 0 {
			break
		}
	}
	s.row = i
	if s.list != nil {
		s.list.ScrollTo(i, 0)
	}
	a.previewRow()
}

// previewRow shows the match of the row chosen in the results in the
// preview tab.
func (a *app) previewRow() {
	s := &a.inFiles
	rows := a.searchRows()
	if s.row < 0 || s.row >= len(rows) || rows[s.row].match < 0 {
		return
	}
	f := s.files[rows[s.row].file]
	a.openMatch(f, f.matches[rows[s.row].match], false)
}

// searchHint is what the view shows before a query: what it does, and
// its keys.
func (a *app) searchHint() {
	p := a.pal
	ui.Column().Style(style.Padding(10, 14, 0, 26), style.Gap(6)).Children(func() {
		ui.Text(locales.SearchHintFind()).Style(style.FontSize(12), style.TextColor(p.muted))
		for _, k := range [][2]string{{"↓", locales.SearchHintResults()}, {"⏎", locales.SearchHintOpen()}, {"⇧⏎", locales.SearchHintPrev()}, {a.keyHint("edit.replaceInFiles"), locales.FindReplace()}} {
			ui.Row().Style(style.Gap(8), style.Align(style.Center)).Children(func() {
				ui.Text(k[0]).Style(style.FontSize(11), style.TextColor(p.muted), style.Padding(0, 5), style.Radius(4), style.Background(p.hover), style.MinWidth(22), style.TextAlign(style.Center))
				ui.Text(k[1]).Style(style.FontSize(11.5), style.TextColor(p.faint))
			})
		}
	})
}

// firstMatchRow is the row of the first match, -1 for none.
func firstMatchRow(rows []searchRow) int {
	for i, r := range rows {
		if r.match >= 0 {
			return i
		}
	}
	return -1
}

// searchHeader is the file row of the result list.
func (a *app) searchHeader(f *searchFile) {
	c := ui.Current()
	p := a.pal
	s := &a.inFiles
	hover := ui.NewSignal(false)
	row := ui.Row().Style(style.Grow(1), style.Gap(6), style.Align(style.Center), style.Height(22), style.Background(p.chrome)).OnHover(hover.Set)
	a.dragFile(row, &fileDrag{path: f.path})
	row.Children(func() {
		ui.DynamicOn(func() bool { a.uiChanges(); return s.collapsed[f.rel] }, func(closed bool) {
			chevron(!closed).Style(style.FontSize(12), style.TextColor(p.muted))
		})
		fi, col := fileIcon(p, f.path)
		iconElement(fi, 14, col)
		ui.Text(filepath.Base(f.path)).Style(style.FontSize(13), style.TextColor(p.text), style.SingleLine(true), style.NoShrink(true))
		if dir := filepath.ToSlash(filepath.Dir(f.rel)); dir != "." {
			ui.Text(dir).Style(style.FontSize(11.5), style.TextColor(p.faint), style.SingleLine(true), style.Shrink(1))
		}
		ui.Spacer()
		ui.Show(func() bool { a.uiChanges(); return hover.Get() && s.replacing }, func() {
			a.smallButton(iconReplaceAll(), locales.SearchReplaceAllInFile()).OnClick(func() {
				a.replaceMatches([]*searchFile{f}, nil)
				a.changed()
			})
		})
		ui.Text(fmt.Sprint(len(f.matches))).Style(style.FontSize(10.5), style.TextColor(p.muted), style.Padding(0, 5), style.Radius(8), style.Background(p.hover))
	})
	row.OnClick(func() {
		if s.collapsed == nil {
			s.collapsed = map[string]bool{}
		}
		s.collapsed[f.rel] = !s.collapsed[f.rel]
		if !s.collapsed[f.rel] {
			if s.unfolded == nil {
				s.unfolded = map[string]time.Time{}
			}
			s.unfolded[f.rel] = c.Now()
			at := s.unfolded[f.rel]
			c.After(motionShow, func() {
				if s.unfolded[f.rel] == at {
					delete(s.unfolded, f.rel)
				}
			})
		}
		s.changed()
		a.changed()
	})
}

// searchMatchRow shows and previews a match. Its drag carries the file and
// the match's location for a drop in an editor column.
func (a *app) searchMatchRow(listRow ui.ListRow, choice *ui.Signal[searchResultKey], r searchResultRow, m searchMatch) {
	c := ui.Current()
	s := &a.inFiles
	hover := ui.NewSignal(false)
	row := ui.Row().Style(style.Grow(1), style.Gap(6), style.Align(style.Center), style.Height(22), style.Padding(0, 0, 0, 30)).OnHover(hover.Set)
	if at := s.unfolded[r.file.rel]; !at.IsZero() && c.Now().Sub(at) < motionShow {
		row.Style(style.Enter(style.Opacity(0)), ui.Animate(&ui.Transition{Animation: ui.Animation{Duration: motionShow, Ease: ui.EaseOut}}))
	}
	surface := listRow.Element()
	a.dragFile(surface, &fileDrag{path: r.file.path, match: &m})
	sidebarRowClick(surface, func(clicks int, _ ui.Modifiers) {
		if clicks >= 2 {
			a.openMatch(r.file, m, true)
		} else {
			s.row = listRow.Index()
			choice.Set(r.key())
			if s.list != nil {
				s.list.Focus()
			}
			a.previewRow()
		}
		a.changed()
	})
	row.Children(func() {
		ui.Spans(func() []ui.Span { a.uiChanges(); return a.matchPreview(m) }).
			Style(style.FontSize(12.5), style.SingleLine(true), style.Grow(1), style.Shrink(1), style.MinWidth(0))
		ui.Show(func() bool { a.uiChanges(); return hover.Get() && s.replacing }, func() {
			a.smallButton(iconReplace(), locales.FindReplace()).OnClick(func() {
				a.replaceMatches([]*searchFile{r.file}, &m)
				a.changed()
			})
		}, func() {
			ui.Text(strconv.Itoa(m.line+1)).Style(style.FontSize(10.5), style.TextColor(a.pal.faint), style.SingleLine(true), style.NoShrink(true), style.Padding(0, 4, 0, 0))
		})
	})
}

// sidebarRowClick passes the pointer's click count and modifiers to a row
// action while also allowing keyboard and accessibility activation.
func sidebarRowClick(row ui.Element, fn func(int, ui.Modifiers)) {
	var clicks int
	row.OnPointer(func(ev ui.PointerEvent) {
		if ev.Kind == ui.PointerRelease && ev.Button == 0 && row.Bounds().Contains(ev.Window) {
			clicks = ev.Clicks
		} else {
			clicks = 0
		}
	}).OnClick(func() {
		count := clicks
		clicks = 0
		fn(count, ui.Current().Modifiers())
	})
}

// previewLead is how many characters of its line a match's row shows
// before it, at most, so that the match shows in a narrow sidebar.
const previewLead = 28

// matchPreview is the line of a match as its row shows it: from a little
// before the match, with the match marked, struck out when replacing and
// followed by what replaces it.
func (a *app) matchPreview(m searchMatch) []ui.Span {
	p := a.pal
	s := &a.inFiles
	pre := strings.TrimLeft(m.pre, " \t")
	if n := utf8.RuneCountInString(pre); n > previewLead {
		cut := 0
		for range n - previewLead {
			_, size := utf8.DecodeRuneInString(pre[cut:])
			cut += size
		}
		pre = "…" + pre[cut:]
	}
	oneLine := func(t string) string { return strings.ReplaceAll(strings.ReplaceAll(t, "\t", " "), "\n", "⏎") }
	spans := []ui.Span{{Text: oneLine(pre), Style: style.TextColor(p.text)}}
	if !s.replacing || s.re == nil {
		spans = append(spans, ui.Span{Text: oneLine(m.hit), Style: style.Of(style.TextColor(p.text), style.Background(p.matchNow))})
	} else {
		with := s.with
		if s.regex && m.longRunes == 0 {
			with = s.re.ReplaceAllString(m.text, replaceTemplate(s.with, true))
		}
		spans = append(spans, ui.Span{Text: oneLine(m.hit), Style: style.Of(style.TextColor(p.text), style.Background(p.removed.Alpha(0.22)), style.Strikethrough(true))})
		if with != "" {
			spans = append(spans, ui.Span{Text: oneLine(with), Style: style.Of(style.TextColor(p.text), style.Background(p.added.Alpha(0.22)))})
		}
	}
	return append(spans, ui.Span{Text: oneLine(m.post), Style: style.TextColor(p.text)})
}

// searchTitleActions are the buttons of the view's title.
func (a *app) searchTitleActions(hovered bool) {
	s := &a.inFiles
	if !hovered {
		return
	}
	a.iconButton(iconRefresh(), locales.Refresh(), false).OnClick(func() {
		a.startSearch()
	})
	allFolded := len(s.files) > 0
	for _, f := range s.files {
		allFolded = allFolded && s.collapsed[f.rel]
	}
	label := locales.SearchCollapseAll()
	if allFolded {
		label = locales.SearchExpandAll()
	}
	a.iconButton(iconCollapse(), label, false).Disabled(len(s.files) == 0).OnClick(func() {
		s.collapsed = map[string]bool{}
		for _, f := range s.files {
			s.collapsed[f.rel] = !allFolded
		}
		s.changed()
	})
	a.iconButton(iconX(), locales.SearchClearResults(), false).Disabled(s.query == "").OnClick(func() {
		s.query = ""
		a.startSearch()
		s.input.Focus()
	})
}
