// Package pagedtext implements editable, disk-backed UTF-8 documents.
package pagedtext

import (
	"bytes"
	"context"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"unicode/utf8"

	"lidelle/internal/fileio"
	"lidelle/internal/kernel/text"
)

const Threshold = 512 << 10

// WindowEditSlack lets a visible page grow during a series of edits before
// it is read again at its ordinary size.
const WindowEditSlack = 1024

var (
	ErrDiskConflict = errors.New("document changed on disk")
	ErrInvalidUTF8  = errors.New("document is not UTF-8 text")
	ErrNotOpen      = errors.New("paged document is closed")
	ErrStale        = errors.New("paged document revision changed")
	ErrEdit         = errors.New("invalid text edit")
	ErrEnding       = errors.New("invalid line ending")
)

type Edit struct {
	Span text.Span
	Text string
}

// Open pins a private original and starts the sparse index in the background.
// Invalid UTF-8 or NUL at the beginning can fall back to the caller's legacy
// encoding path before any large allocation is made.
func Open(ctx context.Context, path string) (*Paged, fs.FileInfo, error) {
	path, err := filepath.Abs(path)
	if err != nil {
		return nil, nil, err
	}
	f, stamp, err := fileio.Open(path)
	if err != nil {
		return nil, nil, err
	}
	retained := false
	defer func() {
		if !retained {
			f.Close()
		}
	}()
	var probe [8000 + utf8.UTFMax]byte
	data := probe[:min(stamp.Size(), int64(len(probe)))]
	if err := readAt(f, data, 0); err != nil {
		return nil, nil, err
	}
	end := min(len(data), 8000)
	if end < len(data) {
		end = boundaryIn(data, end)
	}
	if bytes.IndexByte(data[:end], 0) >= 0 || !utf8.Valid(data[:end]) {
		return nil, nil, ErrInvalidUTF8
	}
	if err := ctx.Err(); err != nil {
		return nil, nil, err
	}
	source, err := openPageSource(ctx, f, stamp, path)
	if err != nil {
		return nil, nil, err
	}
	retained = true
	p, err := newPaged(source, stamp.Size(), text.InspectLineEndings(data[:end]))
	if err != nil {
		source.release()
		return nil, nil, err
	}
	if err := fileio.CheckVersion(path, f, stamp); err != nil {
		p.Close()
		return nil, nil, err
	}
	p.path, p.stamp = path, stamp
	p.startIndex()
	return p, stamp, nil
}

func (p *Paged) Version() uint64 {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.version
}

func (p *Paged) TextStart() int64 {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.state.start()
}

func (p *Paged) LineEnding() text.LineEnding {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.state.meta.LineEnding
}

// SetLineEnding changes the output for future saves. Existing pieces remain
// addressable at their original byte offsets.
func (p *Paged) SetLineEnding(ending text.LineEnding) (bool, error) {
	return p.setMeta(text.TextMeta{BOM: p.BOM(), LineEnding: ending})
}

func (p *Paged) Replace(page Page, from, to int, value string) (bool, error) {
	return p.applyEdits(&page, []Edit{{Span: text.Span{Start: from, End: to}, Text: value}})
}

// ReplaceWindow applies an edit from a viewport's already updated text. A
// nonempty returned page can keep using that viewport without reading it
// back from the piece table.
func (p *Paged) ReplaceWindow(page Page, from, to int, updated string) (Page, bool, error) {
	end := len(updated) - (len(page.Text) - to)
	if from < 0 || to < from || to > len(page.Text) || end < from ||
		updated[:from] != page.Text[:from] || updated[end:] != page.Text[to:] {
		return Page{}, false, ErrEdit
	}
	replacement := updated[from:end]
	changed, err := p.Replace(page, from, to, replacement)
	if err != nil || !changed ||
		strings.ContainsAny(page.Text[from:to], "\n") || strings.ContainsAny(replacement, "\r\n") ||
		len(updated)+len(page.crlf) > maxWindow+WindowEditSlack {
		return Page{}, changed, err
	}
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.closed || p.version != page.version+1 || len(p.mappings[len(p.mappings)-1].repairs) != 0 {
		return Page{}, true, nil
	}
	delta := len(updated) - len(page.Text)
	page.crlf = shiftEndings(page.crlf, from, delta)
	page.cr = shiftEndings(page.cr, from, delta)
	page.Text, page.version = updated, p.version
	page.End += int64(delta)
	return page, true, nil
}

// An edit without line breaks changes only the offsets of endings after it.
// Other views can still hold the old page and its offset tables.
func shiftEndings(offsets []uint16, from, delta int) []uint16 {
	if delta == 0 || len(offsets) == 0 || int(offsets[len(offsets)-1]) <= from {
		return offsets
	}
	first := sort.Search(len(offsets), func(i int) bool { return int(offsets[i]) > from })
	offsets = slices.Clone(offsets)
	for i := first; i < len(offsets); i++ {
		offsets[i] = uint16(int(offsets[i]) + delta)
	}
	return offsets
}

// Apply edits normalized UTF-8 byte spans as one undo step. The spans must be
// sorted and disjoint.
func (p *Paged) Apply(edits []Edit) (bool, error) { return p.applyEdits(nil, edits) }

// Undo applies the last operation from the undo history, or redo history when
// redo is true.
func (p *Paged) Undo(redo bool) bool { return p.undoEdit(redo) }

func (p *Paged) Indexed() bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.closed {
		return false
	}
	p.index.mu.Lock()
	defer p.index.mu.Unlock()
	return p.index.scanned.bytes == p.index.end-p.index.start
}

// IndexDone closes when the background build completes or is canceled.
func (p *Paged) IndexDone() <-chan struct{} { return p.indexDone }

func (p *Paged) MatchesDisk(info fs.FileInfo) bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.stamp != nil && fileio.SameVersion(p.stamp, info)
}

// Relocate follows a path renamed by the editor. Keep the old disk stamp so
// saving still detects other changes made to that same file.
func (p *Paged) Relocate(path string) {
	p.saveMu.Lock()
	defer p.saveMu.Unlock()
	if absolute, err := filepath.Abs(path); err == nil {
		p.path = absolute
	}
}

// Save stages a revision, confirms disk identity again, and replaces the
// destination atomically. A concurrent edit can invalidate a staged save.
func (p *Paged) Save(ctx context.Context, target string, force bool) (fs.FileInfo, error) {
	p.saveMu.Lock()
	defer p.saveMu.Unlock()
	target, err := filepath.Abs(target)
	if err != nil {
		return nil, err
	}
	c, err := p.capture()
	if err != nil {
		return nil, err
	}
	defer c.Close()
	actual, err := fileio.InspectStamp(ctx, target)
	if err != nil {
		return nil, err
	}
	samePath := p.path == target
	sameStamp := samePath && actual.Exists && p.stamp != nil && fileio.SameVersion(p.stamp, actual.Info())
	if samePath && !sameStamp && !force {
		actual, err = fileio.Inspect(ctx, target)
		if err != nil {
			return nil, saveError(err)
		}
		baseline := fileio.Fingerprint{Exists: true, Size: p.stamp.Size(), Mode: p.stamp.Mode(), ModTime: p.stamp.ModTime().UnixNano()}
		matches, err := matchesPagedDisk(ctx, baseline, actual, c)
		if err != nil {
			return nil, saveError(err)
		}
		if !matches {
			return nil, ErrDiskConflict
		}
	}
	staged, err := stagePage(ctx, target, actual, c, sameStamp)
	if err != nil {
		return nil, saveError(err)
	}
	defer staged.Close()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return nil, ErrNotOpen
	}
	if p.version != c.version {
		return nil, ErrStale
	}
	if err := staged.Commit(ctx, actual.Check); err != nil {
		return nil, saveError(err)
	}
	info := staged.Info()
	if now, err := os.Stat(target); err == nil && os.SameFile(now, info) {
		info = now
	}
	p.path, p.stamp = target, info
	p.saved, p.disk = p.state, p.state
	return info, nil
}

func saveError(err error) error {
	if errors.Is(err, fileio.ErrChanged) {
		return errors.Join(ErrDiskConflict, err)
	}
	return err
}
