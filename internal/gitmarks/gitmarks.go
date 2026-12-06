// Package gitmarks finds the lines of a file changed since Git's last
// commit, which the editor's gutter marks.
package gitmarks

import (
	"bytes"
	"context"
	"io"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/linediff"
	"lidelle/internal/vfs"
)

// Marks are the lines of a document changed since Git's last commit. The
// text of the file at HEAD is read, and the lines compared with it, in
// the background.
type Marks struct {
	// Lines are the marks of the lines, one each; Version the version of
	// the text they are of.
	Lines   []linediff.Kind
	Version uint64
	// Hunks are the runs of lines changed, against the lines at HEAD,
	// of the same version.
	Hunks []linediff.Hunk

	base   []string // the lines at HEAD; nil for a file Git has none of
	of     []string // the base the hunks are of
	loaded bool
	cr     bool
	blob   string // object ID of the last base, so a ref check can reuse it
	closed bool
	wake   *bg.Timer
	cancel context.CancelFunc
	// head reads the base, of the path, again when HEAD may have moved.
	head bg.Refresher[string]

	diffed  bool // the marks are of the base read last
	running bool
	started time.Time // when the last comparison started
	waiting bool      // a comparison waits for the pause between them
}

// diffPause is the least time between two comparisons of a document's
// lines, so that typing in a long one does not keep a core comparing.
const diffPause = 150 * time.Millisecond

// MaxBytes bounds both versions kept while computing gutter marks. The
// editor can still display and edit larger documents.
const MaxBytes = 4 << 20

const (
	maxLines = 200_000
	maxEdits = 512
)

// Refresh reads the base of the file at path again, when it may have
// changed, and compares the lines of snap once its text changed. The work
// in the background reports through post, which runs a function on the
// goroutine that calls Refresh.
func (g *Marks) Refresh(path string, snap ui.TextSnapshot, post func(func())) {
	g.RefreshEditor(path, snap, false, post)
}

// RefreshEditor compares a full editor buffer with HEAD. cr indicates that
// the buffer treats standalone carriage returns as line separators.
func (g *Marks) RefreshEditor(path string, snap ui.TextSnapshot, cr bool, post func(func())) {
	if snap.ByteLen() > MaxBytes || snap.LineCount() > maxLines {
		return
	}
	g.refreshText(path, snap.Version(), func(context.Context) (string, bool) { return snap.String(), true }, cr, post)
}

// RefreshText lets a paged document supply a bounded, captured revision.
// read runs in the background only if Git has a base to compare it with.
func (g *Marks) RefreshText(path string, version uint64, read func(context.Context) (string, bool), post func(func())) {
	g.refreshText(path, version, read, false, post)
}

func (g *Marks) refreshText(path string, version uint64, read func(context.Context) (string, bool), cr bool, post func(func())) {
	if path == "" || g.closed {
		return
	}
	if g.cr != cr {
		g.cr = cr
		g.loaded, g.diffed, g.blob = false, false, ""
	}
	if !g.loaded && !g.head.Running() {
		g.head.Invalidate()
	}
	if g.head.Start(path) {
		dir, name := filepath.Dir(path), filepath.Base(path)
		previous := g.blob
		bg.Go(func() {
			id, err := vfs.Output(dir, "git", "rev-parse", "--verify", "HEAD:./"+name)
			blob := strings.TrimSpace(string(id))
			var base []string
			if err == nil && blob != previous {
				base = readBase(dir, blob, cr)
			}
			post(func() {
				if g.closed || !g.head.Done(path) || g.cr != cr || err == nil && g.blob == blob && g.loaded {
					return
				}
				g.loaded, g.diffed = true, false
				// The marks of the old base show until those of the new.
				g.base = nil
				if err == nil {
					g.base, g.blob = base, blob
				}
				if g.base == nil {
					g.Lines, g.Hunks, g.of = nil, nil, nil
					if err != nil {
						g.blob = ""
					}
				}
			})
		})
	}
	if !g.loaded || g.base == nil || g.running || g.waiting || g.diffed && g.Version == version {
		return
	}
	if wait := diffPause - time.Since(g.started); g.diffed && wait > 0 {
		g.waiting = true
		g.wake = bg.AfterFunc(wait, func() {
			post(func() { g.waiting, g.wake = false, nil })
		})
		return
	}
	g.running, g.started = true, time.Now()
	base := g.base
	ctx, cancel := context.WithCancel(context.Background())
	g.cancel = cancel
	bg.Go(func() {
		defer cancel()
		text, ok := read(ctx)
		if ctx.Err() != nil {
			return
		}
		if !ok || len(text) > MaxBytes || strings.Count(text, "\n") >= maxLines {
			post(func() {
				g.running, g.cancel = false, nil
				g.diffed, g.Version = true, version
			})
			return
		}
		lines := strings.Split(text, "\n")
		hunks := linediff.HunksWithin(base, lines, maxEdits)
		marks := linediff.Marks(hunks, len(lines))
		post(func() {
			g.running, g.cancel = false, nil
			if !g.closed && g.loaded && sameLines(g.base, base) {
				g.Lines, g.Hunks, g.of, g.Version, g.diffed = marks, hunks, base, version, true
			}
		})
	})
}

func readBase(dir, blob string, cr bool) []string {
	size, err := vfs.Output(dir, "git", "cat-file", "-s", blob)
	if err != nil {
		return nil
	}
	n, err := strconv.Atoi(strings.TrimSpace(string(size)))
	if err != nil || n > MaxBytes {
		return nil
	}
	cmd, err := vfs.Command(dir, nil, nil, "git", "cat-file", "blob", blob)
	if err != nil {
		return nil
	}
	out, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return nil
	}
	b, err := io.ReadAll(io.LimitReader(out, MaxBytes+1))
	if len(b) > MaxBytes {
		_ = cmd.Process.Kill()
	}
	if cmd.Wait() != nil || err != nil || len(b) != n || bytes.Count(b, []byte{'\n'}) >= maxLines {
		return nil
	}
	base := strings.ReplaceAll(string(b), "\r\n", "\n")
	if cr {
		base = strings.ReplaceAll(base, "\r", "\n")
		if strings.Count(base, "\n") >= maxLines {
			return nil
		}
	}
	return strings.Split(base, "\n")
}

// Close drops the base and the last comparison and discards work in flight.
func (g *Marks) Close() {
	if g.wake != nil {
		g.wake.Stop()
	}
	if g.cancel != nil {
		g.cancel()
	}
	*g = Marks{closed: true}
}

// Base returns the lines of the file at HEAD that the hunks are of, nil
// for a file Git has none of.
func (g *Marks) Base() []string { return g.of }

// HeadMoved has the next Refresh read the base again, as when a commit
// may have been made.
func (g *Marks) HeadMoved() { g.head.Invalidate() }

// sameLines reports whether two bases are one.
func sameLines(a, b []string) bool {
	return len(a) == len(b) && (len(a) == 0 || &a[0] == &b[0])
}
