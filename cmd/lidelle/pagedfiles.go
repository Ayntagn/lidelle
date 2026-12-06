package main

import (
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/egoist/mygo/ui"
	"golang.org/x/text/transform"

	"lidelle/internal/bg"
	"lidelle/internal/editorconfig"
	"lidelle/internal/fileio"
	"lidelle/internal/highlight"
	"lidelle/internal/kernel/text"
	"lidelle/internal/pagedtext"
	"lidelle/internal/remote"
	"lidelle/internal/vfs"
	"lidelle/locales"
)

type localLoad struct {
	info   fs.FileInfo
	data   []byte
	paged  *pagedtext.Paged
	err    error
	config *configLoad
}

func openLocalText(ctx context.Context, path string) localLoad {
	info, err := os.Lstat(path)
	if err != nil {
		return localLoad{err: err}
	}
	if info.Mode().IsRegular() && pagesLocalText(path, info.Size()) {
		p, stat, err := pagedtext.Open(ctx, path)
		if err == nil {
			return localLoad{info: stat, paged: p}
		}
		if !errors.Is(err, pagedtext.ErrInvalidUTF8) {
			return localLoad{err: err}
		}
		// The paging probe also rejects legacy text. A NUL outside a UTF-16
		// BOM identifies binary data without reading the rest into memory.
		if !isCSVPath(path) && !strings.EqualFold(filepath.Ext(path), ".svg") && localBinaryProbe(path, info.Size()) {
			return localLoad{info: info, err: errBinary}
		}
	}
	info, data, err := vfs.ReadFileInfo(path, maxOpenBytes)
	return localLoad{info: info, data: data, err: err}
}

func localBinaryProbe(path string, size int64) bool {
	f, _, err := fileio.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()
	var head [8000 + utf8.UTFMax]byte
	n, err := io.ReadFull(f, head[:])
	if err != nil && err != io.ErrUnexpectedEOF {
		return false
	}
	data := head[:n]
	if bytes.HasPrefix(data, utf16LEText.bom) || bytes.HasPrefix(data, utf16BEText.bom) {
		return false
	}
	if size > maxOpenBytes {
		_, _, text := decodeText(data, systemText())
		return !text
	}
	data = bytes.TrimPrefix(data, utf8BOMText.bom)
	return bytes.IndexByte(data[:min(len(data), 8000)], 0) >= 0
}

func pagesLocalText(path string, size int64) bool {
	// The JSON Lines table indexes a full rope snapshot. Keep its desktop
	// behavior within the existing read limit, and offer paged source text
	// for files that previously exceeded that limit.
	return size >= pagedtext.Threshold && (!isJSONLPath(path) || size > maxOpenBytes)
}

func (d *document) closePaged() {
	if d.pagedLoad != nil {
		d.pagedLoad()
		d.pagedLoad = nil
	}
	if d.paged != nil {
		d.paged.Close()
		d.paged = nil
	}
	for _, ed := range d.views {
		ed.closePagedView()
	}
}

func (a *app) pagedLoaded(d *document, loaded localLoad) {
	defer d.readDone()
	d.closePaged()
	d.sync, d.loadErr, d.longLine = syncIdle, nil, 0
	d.paged = loaded.paged
	a.lspDoc("close", d)
	p := d.paged
	d.pagedCount, d.pagedLines = 0, 0
	select {
	case <-p.IndexDone():
		d.pagedLineCount()
	default:
		go func() {
			<-p.IndexDone()
			a.post(func() {
				if d.paged == p {
					d.pagedLineCount()
				}
			})
		}()
	}
	d.buf.Set("")
	d.hist = history{}
	d.markSaved()
	d.stamp = stampOf(loaded.info)
	d.ending = text.LF
	if d.paged.LineEnding() == text.CRLF {
		d.ending = text.CRLF
	}
	d.diskEnding = d.ending
	d.editorConfigIndent(editorconfig.Properties{})
	d.encoding = nil
	if d.paged.BOM() {
		d.encoding = utf8BOMText
	}
	for _, ed := range d.views {
		if ed.preview != nil && !isCSV(d) && !isSVG(d) {
			ed.preview.stop()
			ed.preview = nil
		}
		ed.live, ed.pending = false, nil
		ed.sel, ed.caret = [2]int{}, 0
		if ts := ed.restoreTab; ts != nil {
			ed.restoreTab = nil
			a.restoreEditor(ed, *ts)
		}
		if target := ed.loadedTarget; target != nil {
			ed.loadedTarget = nil
			target(ed)
		}
	}
	a.find.stale = true
}

func (d *document) savePaged() error {
	force := d.pagedForce
	d.pagedForce = false
	return d.savePagedTo(d.path, force)
}

func (d *document) savePagedTo(path string, force bool) error {
	if err := d.preparePagedSave(); err != nil {
		return err
	}
	info, err := d.paged.Save(context.Background(), path, force)
	if err != nil {
		return err
	}
	d.stamp = stampOf(info)
	d.diskEnding, d.diskTold = d.ending, false
	return nil
}

func (d *document) preparePagedSave() error {
	if err := d.flushPagedViews(); err != nil {
		return err
	}
	if (d.ending == text.CRLF) != (d.paged.LineEnding() == text.CRLF) {
		if _, err := d.paged.SetLineEnding(d.ending); err != nil {
			return err
		}
	}
	return nil
}

func (a *app) writePaged(d *document) {
	force := d.pagedForce
	d.pagedForce = false
	if err := d.preparePagedSave(); err != nil {
		a.answerSaves(d, err)
		a.nextSave(d)
		return
	}
	model, path, ending := d.paged, d.path, d.ending
	d.sync = syncSaving
	bg.Go(func() {
		info, err := model.Save(context.Background(), path, force)
		a.post(func() {
			if d.sync != syncSaving {
				return
			}
			d.sync = syncIdle
			switch {
			case d.paged != model || d.path != path:
				a.answerSaves(d, errNotSaved)
			case errors.Is(err, pagedtext.ErrStale):
				// An edit raced staging. Try the new revision under the same
				// disk checks, together with any newer save requests.
				d.pagedForce = force
				d.queued = append(d.waiters, d.queued...)
				d.waiters = nil
			case errors.Is(err, pagedtext.ErrDiskConflict):
				d.sync = syncConflict
				d.waiters = append(d.waiters, d.queued...)
				d.queued = nil
				if slices.ContainsFunc(d.waiters, func(w saveWaiter) bool { return !w.auto }) {
					a.savePagedConflict(d)
				} else {
					a.answerSaves(d, errNotSaved)
				}
			case err != nil:
				a.answerSaves(d, err)
			default:
				d.stamp = stampOf(info)
				d.diskEnding, d.diskTold = ending, false
				a.answerSaves(d, nil)
			}
			a.nextSave(d)
		})
	})
}

func (d *document) flushPagedViews() error {
	for _, ed := range d.views {
		if err := ed.flushPagedEdit(); err != nil {
			return err
		}
	}
	return nil
}

func (a *app) savePagedAs(d *document, path string) {
	if d.locked() {
		return
	}
	if path == d.path {
		a.saveDoc(d, nil)
		return
	}
	if remote.Is(path) {
		a.fail("%s", locales.FailSave(d.name(), locales.CmdFileLoadFullBuffer()))
		return
	}
	if slices.ContainsFunc(a.docs, func(other *document) bool { return other.path == path }) {
		a.fail("%s", locales.FailSave(d.name(), locales.ErrNameExists()))
		return
	}
	if err := d.savePagedTo(path, false); err != nil {
		a.fail("%s", locales.FailSave(d.name(), err.Error()))
		return
	}
	old := d.path
	d.path, d.markdown = path, false
	d.diskGone, d.autoSave.failed = false, false
	d.language, d.languageOwner, d.lexerOwner = "", "", nil
	d.hl.Close()
	d.hl = highlight.New(highlight.Lexer(path), a.invalidate)
	for _, ed := range d.views {
		if s := ed.pageView; s != nil {
			if s.lexer != nil {
				s.lexer.Close()
				s.lexer = nil
			}
			s.lexVersion = 0
		}
	}
	if a.tree != nil {
		a.tree.Unwatch(old)
		a.tree.Watch(path)
	}
	if d.sync == syncConflict {
		d.sync = syncIdle
		a.answerSaves(d, nil)
		a.nextSave(d)
	}
	a.repositoryForPath(path).git.statusRead.Invalidate()
	a.rememberTabs()
}

func (a *app) savePagedConflict(d *document) {
	a.ask(&confirm{
		title:   locales.DiffChangedOnDisk(d.name()),
		ok:      locales.RemoteOverwrite(),
		okShort: locales.RemoteOverwrite(),
		danger:  true,
		run: func() {
			if d.sync != syncConflict || d.paged == nil {
				return
			}
			d.sync, d.pagedForce = syncIdle, true
			d.queued = append(d.waiters, d.queued...)
			d.waiters = nil
			a.nextSave(d)
		},
		cancel: func() {
			if d.sync == syncConflict {
				a.answerSaves(d, errNotSaved)
			}
		},
	})
}

// Load the full buffer on request so a whole-document feature can use it.
// Take a revision before the read and only install it while it is current.
func (a *app) loadFullBuffer() {
	ed := a.activeEditor()
	if ed == nil || ed.paged == nil || ed.unread() {
		return
	}
	if err := ed.flushPagedViews(); err != nil {
		a.fail("%s", err.Error())
		return
	}
	doc, p := ed.document, ed.paged
	ctx, cancel := context.WithCancel(context.Background())
	if doc.pagedLoad != nil {
		doc.pagedLoad()
	}
	doc.pagedLoad = cancel
	go func() {
		data, version, err := p.Materialize(ctx, maxOpenBytes)
		a.post(func() {
			defer cancel()
			if ctx.Err() != nil || doc.paged != p {
				return
			}
			doc.pagedLoad = nil
			if err != nil {
				a.fail("%s", err.Error())
				return
			}
			if err := doc.flushPagedViews(); err != nil {
				a.fail("%s", err.Error())
				return
			}
			if p.Version() != version {
				a.fail("%s", pagedtext.ErrStale.Error())
				return
			}
			a.installFullBuffer(doc, data)
		})
	}()
}

func (a *app) installFullBuffer(d *document, data []byte) {
	data, enc, long, err := decodeDocument(d.path, data)
	if err != nil {
		a.fail("%s", err.Error())
		return
	}
	if bytes.IndexByte(data, '\r') >= 0 {
		data = bytes.ReplaceAll(data, []byte("\r\n"), []byte("\n"))
		data = bytes.ReplaceAll(data, []byte("\r"), []byte("\n"))
	}
	for _, ed := range d.views {
		if state := ed.pageView; state != nil {
			for i, off := range state.sel {
				at, _ := d.paged.NormalizedOffset(context.Background(), off)
				ed.sel[i] = utf8.RuneCount(data[:min(at, int64(len(data)))])
			}
		}
		ed.selectRange(ed.sel[0], ed.sel[1], true)
	}
	dirty := d.dirty()
	d.closePaged()
	d.buf.Set(string(data))
	d.encoding, d.longLine = enc, long
	if !dirty {
		d.markSaved()
	}
	d.indent = detectIndent(d.buf.Snapshot(), d.path)
	d.measureWidest()
	a.find.stale = true
}

func (d *document) saveLocalSnapshot(ending text.LineEnding, enc *textEncoding) error {
	ctx := context.Background()
	actual, err := fileio.InspectStamp(ctx, d.path)
	if err != nil {
		return err
	}
	mode := fs.FileMode(0o644)
	if actual.Exists {
		mode = actual.Mode.Perm()
		if actual.Mode.Type() == fs.ModeSymlink {
			if target, err := os.Stat(d.path); err == nil {
				mode = target.Mode().Perm()
			}
		}
	}
	snap := d.buf.Snapshot()
	staged, err := fileio.Stage(ctx, d.path, mode, func(w io.Writer) error {
		return writeSnapshot(w, snap, ending, enc)
	})
	if err != nil {
		return err
	}
	defer staged.Close()
	if err := staged.Commit(ctx, actual.Check); err != nil {
		return err
	}
	d.stamp = stampOf(staged.Info())
	d.ending, d.encoding = ending, enc
	d.wrote(snap, ending)
	return nil
}

func writeSnapshot(w io.Writer, snap ui.TextSnapshot, ending text.LineEnding, enc *textEncoding) error {
	var encoder *transform.Writer
	if enc != nil {
		if len(enc.bom) > 0 {
			if _, err := w.Write(enc.bom); err != nil {
				return err
			}
		}
		if enc.enc != nil {
			encoder = transform.NewWriter(w, enc.enc.NewEncoder())
			w = encoder
		}
	}
	if sep := endingSeparator(ending); sep != "\n" {
		w = lineEndingWriter{w, sep}
	}
	_, err := snap.WriteTo(w)
	if encoder != nil {
		err = errors.Join(err, encoder.Close())
		if err != nil {
			return fmtEncodeError(enc, err)
		}
	}
	return err
}

func fmtEncodeError(enc *textEncoding, err error) error {
	return errors.Join(errors.New(locales.ErrCannotEncode(enc.name)), err)
}

type lineEndingWriter struct {
	io.Writer
	separator string
}

func (w lineEndingWriter) Write(data []byte) (int, error) { return w.WriteString(string(data)) }

func (w lineEndingWriter) WriteString(data string) (int, error) {
	written := 0
	for {
		i := strings.IndexByte(data, '\n')
		if i < 0 {
			n, err := io.WriteString(w.Writer, data)
			return written + n, err
		}
		n, err := io.WriteString(w.Writer, data[:i])
		written += n
		if err != nil {
			return written, err
		}
		if _, err := io.WriteString(w.Writer, w.separator); err != nil {
			return written, err
		}
		written++
		data = data[i+1:]
	}
}
