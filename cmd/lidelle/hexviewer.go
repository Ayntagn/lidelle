package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"path/filepath"
	"strconv"
	"strings"
	"sync"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/fileio"
	"lidelle/internal/kernel/media"
	"lidelle/internal/remote"
	"lidelle/internal/vfs"
	"lidelle/locales"
)

const (
	hexRemoteLimit = 8 << 20
	hexQueryLimit  = 3 * media.HexPageSize
)

// mediaFile is an immutable view of the source that a table indexes or a
// Hex viewer reads. A local descriptor can be closed while a read finishes.
type mediaFile struct {
	reader io.ReaderAt
	size   int64
	check  func() error
	close  func()
}

func openMediaFile(path string, remoteLimit int64) (*mediaFile, error) {
	if remote.Is(path) {
		data, err := vfs.ReadFileLimit(path, remoteLimit)
		if err != nil {
			return nil, err
		}
		return &mediaFile{reader: bytes.NewReader(data), size: int64(len(data))}, nil
	}
	f, info, err := fileio.Open(path)
	if err != nil {
		return nil, err
	}
	return &mediaFile{
		reader: f, size: info.Size(),
		check: func() error { return fileio.CheckVersion(path, f, info) },
		close: func() { _ = f.Close() },
	}, nil
}

func (f *mediaFile) release() {
	if f != nil && f.close != nil {
		f.close()
	}
}

func (f *mediaFile) version() error {
	if f.check != nil {
		return f.check()
	}
	return nil
}

// mediaTask hands a result from a worker to the UI. Canceling clears the
// result even when the owning project's UI queue is parked. The UI and
// release paths run on the same thread, so only publishing shares state.
func mediaTask[T any](a *app, owner context.Context, run func(context.Context) (T, error), discard func(T), apply func(T, error)) context.CancelFunc {
	ctx, cancel := context.WithCancel(owner)
	type result struct {
		value T
		err   error
	}
	var mu sync.Mutex
	var pending *result
	take := func() *result {
		mu.Lock()
		defer mu.Unlock()
		found := pending
		pending = nil
		return found
	}
	drop := func(value *result) {
		if value != nil && discard != nil {
			discard(value.value)
		}
	}
	bg.Go(func() {
		defer recoverCrash()
		if ctx.Err() != nil {
			return
		}
		value, err := run(ctx)
		mu.Lock()
		if ctx.Err() != nil {
			mu.Unlock()
			if discard != nil {
				discard(value)
			}
			return
		}
		pending = &result{value, err}
		mu.Unlock()
		a.post(func() {
			if value := take(); value != nil {
				if ctx.Err() == nil {
					apply(value.value, value.err)
				} else {
					drop(value)
				}
			}
			cancel()
		})
	})
	return func() {
		cancel()
		drop(take())
	}
}

type hexFileReader struct{ file *mediaFile }

func (r hexFileReader) ReadAt(p []byte, at int64) (int, error) {
	if err := r.file.version(); err != nil {
		return 0, err
	}
	n, err := r.file.reader.ReadAt(p, at)
	if err == nil {
		err = r.file.version()
	}
	return n, err
}

// MyGo remembers the heights it measures, including for past viewports.
// These tables have uniform rows, so their measurements are disposable
// and can be bounded independently of the number of rows visited.
type mediaList struct {
	ui.ListState
	first, last int
	visits      int
}

func (s *mediaList) compact() {
	first, last := s.Visible()
	if first != s.first || last != s.last {
		s.first, s.last = first, last
		s.visits++
	}
	if s.visits >= 128 {
		s.trim()
	}
}

func (s *mediaList) trim() {
	first, _ := s.Visible()
	s.ListState = ui.ListState{Handle: s.Handle, Columns: s.Columns}
	s.ScrollTo(first, ui.Start)
	s.first, s.last, s.visits = first, first, 0
}

type hexViewer struct {
	file  *mediaFile
	pages *media.HexPages
	ctx   context.Context
	stop  context.CancelFunc

	offset, query string
	findInput     ui.Handle
	asHex         bool
	finding       context.CancelFunc
	copying       context.CancelFunc
	lastQuery     string
	match         int64
	message       string
	err           error

	list          mediaList
	anchor, caret int64 // inclusive selection, kept as two offsets even for a huge file
}

func (h *hexViewer) release() {
	h.cancelFind()
	h.cancelCopy()
	if h.stop != nil {
		h.stop()
		h.list.trim()
	}
	h.file.release()
	h.file, h.pages, h.ctx, h.stop = nil, nil, nil, nil
	h.err, h.message, h.lastQuery = nil, "", ""
}

func (h *hexViewer) cancelFind() {
	if h.finding != nil {
		h.finding()
		h.finding = nil
	}
}

func (h *hexViewer) cancelCopy() {
	if h.copying != nil {
		h.copying()
		h.copying = nil
	}
}

func (h *hexViewer) status() string {
	if h.file == nil {
		return ""
	}
	status := sizeText(h.file.size)
	if h.file.size > 0 {
		status += " · " + locales.HexOffset() + " " + fmt.Sprintf("0x%X", h.caret)
	}
	if h.finding != nil {
		return status + " · " + locales.SearchSearchingEllipsis()
	}
	if h.message != "" {
		return status + " · " + h.message
	}
	return status
}

func (a *app) followHex(v *viewer) {
	h := v.hex
	if h.ctx != nil {
		return
	}
	ctx, stop := context.WithCancel(context.Background())
	h.ctx = ctx
	path := v.path
	stopOpen := mediaTask(a, ctx, func(context.Context) (*mediaFile, error) {
		return openMediaFile(path, hexRemoteLimit)
	}, (*mediaFile).release, func(file *mediaFile, err error) {
		if errors.Is(err, remote.ErrTooLarge) {
			err = errors.New(locales.HexRemoteLimit())
		}
		if err != nil {
			h.err = err
			return
		}
		h.file = file
		h.pages = media.NewHexPages(hexFileReader{file}, file.size)
		h.caret = min(h.caret, max(0, file.size-1))
		h.anchor = min(h.anchor, max(0, file.size-1))
	})
	h.stop = func() {
		stop()
		stopOpen()
	}
}

func (a *app) hexView(c *ui.Context, v *viewer) {
	h := v.hex
	a.followHex(v)
	ui.Column(c.Key("hex-view")).Fill().Background(a.pal.editor).Children(func() {
		a.hexBar(c, v)
		ui.Divider(c)
		switch {
		case h.err != nil:
			a.viewEmpty(c, "file-text", locales.FailOpen(filepath.Base(v.path), h.err.Error()))
		case h.file == nil:
		case h.file.size == 0:
			a.viewEmpty(c, "file-text", locales.HexEmpty())
		default:
			a.hexGrid(c, v)
		}
	})
}

func (a *app) hexBar(c *ui.Context, v *viewer) {
	h := v.hex
	empty := h.file == nil || h.file.size == 0 || h.err != nil
	ui.Row(c.Key("hex-bar")).FillWidth().Padding(4, 8).Gap(4).AlignItems(ui.Center).Shrink(0).Children(func() {
		ui.Box(c.Key("offset")).Width(140).Shrink(1).MinWidth(70).Children(func() {
			goTo := false
			in := a.searchField(c, "hex-offset", &h.offset, locales.HexGoToOffset(), nil, func() {
				goTo = a.iconButton(c, iconArrowRight, locales.HexGoToOffset(), false).Disabled(empty).Clicked()
			})
			if !empty && (goTo || in.Submitted()) {
				a.hexGoToOffset(v)
			}
			if len(h.offset) > 64 {
				h.offset = ""
				h.message = locales.HexBadOffset()
			}
		})
		ui.Box(c.Key("find")).Grow(1).MinWidth(65).Children(func() {
			in := a.searchField(c, "hex-find", &h.query, locales.HexFind(), &h.findInput, nil)
			if in.Changed() {
				h.cancelFind()
				h.lastQuery, h.message = "", ""
				if len(h.query) > hexQueryLimit {
					h.query = ""
					h.message = locales.HexPatternLimit()
				}
			}
			in.HandleInput(func(ev ui.InputEvent) bool {
				if ev.Kind == ui.InputKeyDown && ev.Key == ui.KeyEscape {
					h.cancelFind()
					v.pane.Focus()
					return true
				}
				return a.keyEvent(ev, placeInput)
			})
			if !empty && in.Submitted() {
				a.searchHex(h)
			}
		})
		mode := locales.HexASCII()
		if h.asHex {
			mode = locales.HexMode()
		}
		if a.barButton(c, "hex-mode", mode).Tooltip(locales.HexSearchMode()).Shrink(0).Clicked() {
			h.asHex = !h.asHex
			h.cancelFind()
			h.lastQuery, h.message = "", ""
		}
		if h.finding != nil {
			if a.iconButton(c, iconX, locales.HexCancelSearch(), false).Shrink(0).Clicked() {
				h.cancelFind()
			}
		} else if a.iconButton(c, iconSearch, locales.HexFindNext(), false).Shrink(0).Disabled(empty || h.query == "").Clicked() {
			a.searchHex(h)
		}
		if a.iconButton(c, iconCopy, locales.HexCopy(), false).Shrink(0).Disabled(empty || h.copying != nil).Clicked() {
			a.copyHex(h)
		}
	})
}

func (a *app) hexGrid(c *ui.Context, v *viewer) {
	h, p := v.hex, a.pal
	size := h.file.size
	count := int(min((size-1)/media.HexBytesPerRow+1, int64(int(^uint(0)>>1))))
	digits := max(8, len(strconv.FormatInt(size-1, 16)))
	font, fontSize := a.font.family, min(13, a.font.size)
	charW, _ := c.MeasureText(0, ui.Span{Text: "0", Font: font, Size: fontSize, Features: "tnum"})
	cols := []ui.TableColumn{
		{ID: "offset", Title: locales.HexOffset(), Width: max(90, charW*float32(digits+2)+20), Fixed: true},
		{ID: "hex", Title: locales.HexBytes(), Width: charW*47 + 20, Fixed: true},
		{ID: "ascii", Title: locales.HexASCII(), MinWidth: charW*16 + 20, Fixed: true},
	}
	ctx, dataProblem := h.ctx, false
	h.list.CellMenu = func(m *ui.Menu, i, j int) {
		if m.Item(locales.HexCopy()).Chosen() {
			a.copyHex(h)
		}
	}
	h.list.compact()
	grid := ui.Table(c.Key("hex-grid"), &h.list.ListState, cols, count, func(i, col int) {
		start := int64(i) * media.HexBytesPerRow
		if col == 0 {
			ui.Text(c, fmt.Sprintf("0x%0*X", digits, start)).Font(font).FontSize(fontSize).
				TextColor(p.gutterNow).FontFeatures("tnum").SingleLine()
			return
		}
		row, err := h.pages.Row(int64(i))
		if err != nil {
			if !dataProblem {
				dataProblem = true
				a.post(func() {
					if h.ctx == ctx && ctx.Err() == nil {
						h.cancelFind()
						h.cancelCopy()
						h.stop()
						h.file.release()
						h.file, h.pages, h.err = nil, nil, err
					}
				})
			}
			return
		}
		ascii := col == 2
		width := charW
		if !ascii {
			width *= 3
		}
		line := ui.RichText(c, hexRowSpans(h, p, start, row, ascii)...).Font(font).FontSize(fontSize).
			FontFeatures("tnum").TextColor(p.text).SingleLine()
		n := len(row)
		line.HandleInput(func(ev ui.InputEvent) bool {
			if ev.Kind != ui.InputPointerDown || ev.Button != 0 {
				return false
			}
			at := start + int64(min(max(int(ev.X/max(width, 1)), 0), n-1))
			h.selectByte(at, ev.Mods&ui.Shift != 0)
			v.pane.Focus()
			return true
		})
	}).Bind(&v.pane).Grow(1).Label(locales.HexViewer())
	a.takeKeys(grid, placeViewer, func(ev ui.InputEvent) bool { return a.hexInput(v, ev) })
}

func hexRowSpans(h *hexViewer, p *palette, start int64, row []byte, ascii bool) []ui.Span {
	const digits = "0123456789ABCDEF"
	lo, hi := h.selection()
	var spans []ui.Span
	for i, b := range row {
		var cell string
		if ascii {
			if b < 32 || b > 126 {
				b = '.'
			}
			cell = string(b)
		} else {
			if i > 0 {
				spans = append(spans, ui.Span{Text: " "})
			}
			cell = string([]byte{digits[b>>4], digits[b&15]})
		}
		span := ui.Span{Text: cell}
		if at := start + int64(i); at >= lo && at < hi {
			span.Background = p.selection
		}
		spans = append(spans, span)
	}
	return spans
}

func (h *hexViewer) selectByte(at int64, extend bool) {
	if !extend {
		h.anchor = at
	}
	h.caret = at
}

func (h *hexViewer) selection() (int64, int64) {
	return min(h.anchor, h.caret), max(h.anchor, h.caret) + 1
}

func (a *app) hexInput(v *viewer, ev ui.InputEvent) bool {
	h := v.hex
	if h.file == nil || h.file.size == 0 {
		return false
	}
	if ev.Kind == ui.InputCommand && ev.Text == "copy" {
		a.copyHex(h)
		return true
	}
	if ev.Kind != ui.InputKeyDown {
		return false
	}
	if ev.Mods&(ui.Super|ui.Ctrl) != 0 {
		switch ev.Key {
		case ui.KeyA:
			h.anchor, h.caret = 0, h.file.size-1
			return true
		case ui.KeyC:
			a.copyHex(h)
			return true
		}
	}
	at := h.caret
	switch ev.Key {
	case ui.KeyLeft:
		at--
	case ui.KeyRight:
		at++
	case ui.KeyUp:
		at -= media.HexBytesPerRow
	case ui.KeyDown:
		at += media.HexBytesPerRow
	case ui.KeyPageUp, ui.KeyPageDown:
		first, last := h.list.Visible()
		move := int64(max(1, last-first-1) * media.HexBytesPerRow)
		if ev.Key == ui.KeyPageUp {
			move = -move
		}
		at += move
	case ui.KeyHome:
		at = 0
	case ui.KeyEnd:
		at = h.file.size - 1
	default:
		return false
	}
	h.selectByte(min(max(at, 0), h.file.size-1), ev.Mods&ui.Shift != 0)
	h.list.ScrollIntoView(int(h.caret / media.HexBytesPerRow))
	return true
}

func (a *app) hexGoToOffset(v *viewer) {
	h := v.hex
	s := strings.TrimSpace(h.offset)
	base := 10
	if strings.HasPrefix(s, "0x") || strings.HasPrefix(s, "0X") {
		s = s[2:]
		base = 16
	}
	at, err := strconv.ParseUint(s, base, 63)
	if err != nil || at >= uint64(h.file.size) {
		h.message = locales.HexBadOffset()
		return
	}
	h.message = ""
	h.selectByte(int64(at), false)
	h.list.ScrollTo(int(at/media.HexBytesPerRow), ui.Center)
	v.pane.Focus()
}

func hexPattern(query string, asHex bool) ([]byte, error) {
	if len(query) > hexQueryLimit {
		return nil, errors.New(locales.HexPatternLimit())
	}
	if asHex {
		digits := strings.Join(strings.Fields(query), "")
		if len(digits) > 2*media.HexPageSize {
			return nil, errors.New(locales.HexPatternLimit())
		}
		pattern, err := hex.DecodeString(digits)
		if err != nil || len(pattern) == 0 {
			return nil, errors.New(locales.HexBadPattern())
		}
		return pattern, nil
	}
	if len(query) > media.HexPageSize {
		return nil, errors.New(locales.HexPatternLimit())
	}
	if query == "" || strings.ContainsFunc(query, func(r rune) bool { return r > 127 }) {
		return nil, errors.New(locales.HexBadASCII())
	}
	return []byte(query), nil
}

func (a *app) searchHex(h *hexViewer) {
	h.cancelFind()
	h.message = ""
	if h.file == nil {
		return
	}
	pattern, err := hexPattern(h.query, h.asHex)
	if err != nil {
		h.message = err.Error()
		return
	}
	from := h.caret
	if h.lastQuery == h.query {
		from = h.match + 1
	}
	query, file := h.query, h.file
	ctx, stop := context.WithCancel(h.ctx)
	h.finding = stop
	bg.Go(func() {
		defer recoverCrash()
		reader := hexFileReader{file}
		at, err := media.FindHex(ctx, reader, file.size, from, pattern)
		if at < 0 && err == nil && from > 0 {
			// Wrap, reading through any pattern that starts just before
			// from and ends after it.
			end := from + min(int64(len(pattern)-1), file.size-from)
			at, err = media.FindHex(ctx, reader, end, 0, pattern)
		}
		if ctx.Err() != nil {
			return
		}
		a.post(func() {
			if ctx.Err() != nil {
				return
			}
			h.cancelFind()
			switch {
			case err != nil:
				h.message = err.Error()
			case at < 0:
				h.message = locales.FindNoResults()
			default:
				h.lastQuery, h.match = query, at
				h.anchor, h.caret = at+int64(len(pattern))-1, at
				h.list.ScrollTo(int(at/media.HexBytesPerRow), ui.Center)
			}
		})
	})
}

func (a *app) copyHex(h *hexViewer) {
	if h.file == nil || h.file.size == 0 || h.copying != nil {
		return
	}
	lo, hi := h.selection()
	if hi-lo > media.HexCopyLimit {
		h.message = locales.HexCopyLimit()
		return
	}
	file, ctx := h.file, h.ctx
	h.message = ""
	h.copying = mediaTask(a, ctx, func(context.Context) (string, error) {
		return media.CopyHex(hexFileReader{file}, file.size, lo, hi)
	}, nil, func(value string, err error) {
		h.copying = nil
		if err != nil {
			h.message = err.Error()
			return
		}
		a.services.WriteClipboard(value)
	})
}
