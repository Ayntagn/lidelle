package main

import (
	"bytes"
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"math"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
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

// Retain only a window of row identities. The CSV index and the hex
// reader both support files with millions of rows without loading them.
const mediaWindowRows = 4096

type mediaList struct {
	rows         *ui.ListElement[int, int]
	firstVisible *ui.Signal[int]
	rowHeight    float32
	window       *ui.Signal[int]
	columns      *ui.Signal[ui.TableLayout]
	count        int
	first        int
}

func (s *mediaList) items(count int, key func(int) int) func() []int {
	s.count = count
	s.first = min(s.first, max(0, count-1))
	window := ui.NewSignal(s.windowStart(s.first))
	s.window = window
	if s.columns == nil {
		s.columns = ui.NewSignalFunc(ui.TableLayout{}, nil)
	}
	return func() []int {
		start := window.Get()
		items := make([]int, min(mediaWindowRows, count-start))
		for i := range items {
			items[i] = start + i
			if key != nil {
				items[i] = key(start + i)
			}
		}
		return items
	}
}

func (s *mediaList) windowStart(first int) int {
	return clampInt(first-mediaWindowRows/2, 0, max(0, s.count-mediaWindowRows))
}

func clampInt(v, lo, hi int) int { return min(max(v, lo), hi) }

func (s *mediaList) bind(rows *ui.ListElement[int, int], rowHeight float32, resized func()) {
	s.rows, s.rowHeight = rows, rowHeight
	top := ui.NewScrollState()
	rows.TrackScroll(top)
	window, size := s.window, rows.Size()
	rows.ScrollTo(s.first-window.Peek(), style.Start)
	type place struct {
		y, height float32
	}
	firstVisible := ui.NewSignal(s.first)
	s.firstVisible = firstVisible
	ui.Watch(func() place {
		return place{top.Y(), size.Get().Height}
	}, func(next, _ place) {
		first, last := rows.Visible()
		if first < last {
			s.first = window.Peek() + first
			// Recenter before the viewport meets a temporary edge.
			if first < mediaWindowRows/8 || last > mediaWindowRows*7/8 {
				if start := s.windowStart(s.first); start != window.Peek() {
					window.Set(start)
					within := next.y - float32(first)*rowHeight
					top.ScrollTo(0, float32(s.first-start)*rowHeight+within)
				}
			}
			firstVisible.Set(s.first)
		}
		if resized != nil {
			resized()
		}
	})
	if s.count > mediaWindowRows {
		rows.ScrollbarAxes(true, false)
		s.scrollRange(rows, firstVisible, size, rowHeight)
	}
	ui.OnCleanup(func() {
		if s.rows == rows {
			s.rows, s.window, s.firstVisible = nil, nil, nil
		}
	})
}

// scrollRange exposes the full-file scrollbar even though the table only
// holds a window of row keys. Its own content is a single transparent box.
func (s *mediaList) scrollRange(rows *ui.ListElement[int, int], first *ui.Signal[int], size ui.Reader[ui.Size], rowHeight float32) {
	const headerHeight = 33
	track := ui.NewScrollState()
	// Keep coordinates in the range where float32 has point precision.
	height := float32(min(float64(s.count)*float64(rowHeight), 1<<24))
	c := ui.Current()
	bar := ui.ScrollView().Key("media-scroll-range").Style(
		style.Position(style.Absolute), style.Top(headerHeight), style.Right(0), style.Bottom(0),
		style.Width(func() float32 { return max(c.Theme().ScrollbarWidth, 8) + 6 }),
	).TrackScroll(track).KeepScrollbars(true)
	bar.OnScroll(func(ev ui.ScrollEvent) bool { return rows.ScrollBy(ev.DY) })
	bar.Children(func() { ui.Box().Style(style.Height(height), style.NoShrink(true)).PassThrough(true) })
	extent := func() int {
		inView := int(size.Get().Height / rowHeight)
		return max(s.count-max(1, inView), 1)
	}
	var fromRows float32
	var synchronizing bool
	ui.Watch(func() float32 {
		return float32(float64(first.Get())/float64(extent())) * track.MaxY()
	}, func(y, _ float32) {
		y = min(y, track.MaxY())
		if math.Abs(float64(track.Y()-y)) > 0.5 {
			fromRows, synchronizing = y, true
			track.ScrollTo(0, y)
		}
	})
	ui.Watch(track.Y, func(y, _ float32) {
		if synchronizing && math.Abs(float64(y-fromRows)) < 1 {
			synchronizing = false
			return
		}
		synchronizing = false
		if end := track.MaxY(); end > 0 {
			at := int(math.Round(float64(y) / float64(end) * float64(extent())))
			s.ScrollTo(at, style.Start)
		}
	})
}

func (s *mediaList) Visible() (int, int) {
	if s.rows == nil || !s.rows.Valid() {
		return s.first, s.first
	}
	first, last := s.rows.Visible()
	start := s.window.Peek()
	return start + first, start + last
}

func (s *mediaList) ScrollTo(row int, align style.Alignment) {
	if s.rows == nil || !s.rows.Valid() {
		s.first = max(0, row)
		return
	}
	row = clampInt(row, 0, max(0, s.count-1))
	visible := max(1, int(s.rows.Bounds().H/s.rowHeight))
	first := s.first
	switch align {
	case style.Start:
		first = row
	case style.Center:
		first = row - visible/2
	case style.End:
		first = row - visible + 1
	default:
		first = min(row, max(first, row-visible+1))
	}
	s.first = clampInt(first, 0, max(0, s.count-visible))
	start := s.window.Peek()
	if row < start || row >= start+mediaWindowRows || align == style.Center {
		start = s.windowStart(s.first)
		s.window.Set(start)
	}
	s.firstVisible.Set(s.first)
	s.rows.ScrollTo(row-start, align)
}

type hexViewer struct {
	file  *mediaFile
	pages *media.HexPages
	ctx   context.Context
	stop  context.CancelFunc

	offset, query string
	findInput     *ui.TextInputElement
	wantFind      bool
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

func (a *app) hexView(v *viewer) {
	h := v.hex
	ui.Watch(a.uiChanges, func(_, _ uint64) {
		if a.hidesMedia() {
			h.release()
			return
		}
		a.followHex(v)
	})
	ui.Column().Key("hex-view").Style(style.Width(style.Fill), style.Height(style.Fill),
		style.Background(func() style.Color { a.uiChanges(); return a.pal.editor }),
	).Children(func() {
		a.hexBar(v)
		ui.Divider()
		ui.Show(func() bool { a.uiChanges(); return h.err != nil }, func() {
			a.viewEmpty("file-text", locales.FailOpen(filepath.Base(v.path), h.err.Error()))
		})
		ui.Show(func() bool { a.uiChanges(); return h.file != nil && h.file.size == 0 }, func() {
			a.viewEmpty("file-text", locales.HexEmpty())
		})
		ui.For(func() []*mediaFile {
			a.uiChanges()
			if h.file == nil || h.file.size == 0 {
				return nil
			}
			return []*mediaFile{h.file}
		}, func(f *mediaFile) *mediaFile { return f }, func(f *mediaFile) {
			a.hexGrid(v, f)
		})
	})
}

func (h *hexViewer) focusFind() {
	if h.findInput == nil || !h.findInput.Valid() {
		h.wantFind = true
		return
	}
	h.findInput.Focus()
	h.findInput.SetTextSelection(0, utf8.RuneCountInString(h.query))
}

func (a *app) hexBar(v *viewer) {
	h := v.hex
	empty := func() bool { a.uiChanges(); return h.file == nil || h.file.size == 0 || h.err != nil }
	ui.Row().Key("hex-bar").Style(style.Width(style.Fill), style.Padding(4, 8), style.Gap(4), style.Align(style.Center), style.NoShrink(true)).Children(func() {
		ui.Box().Key("offset").Style(style.Width(140), style.Shrink(1), style.MinWidth(70)).Children(func() {
			var input ui.Element
			offset := ui.NewSignal(h.offset)
			goTo := func() {
				if !empty() {
					a.hexGoToOffset(v)
					a.changed()
				}
			}
			a.mediaField(func() bool { return input.Focused() }, 4).Children(func() {
				in := ui.TextInputBase(offset).Placeholder(locales.HexGoToOffset()).OnSubmit(goTo)
				input = a.textKeys(in.Element).Key("hex-offset").Label(locales.HexGoToOffset()).Style(style.Grow(1), style.MinWidth(0), style.FontSize(12.5))
				in.OnChange(func() {
					h.offset = offset.Peek()
					if len(h.offset) > 64 {
						h.offset = ""
						offset.Set("")
						h.message = locales.HexBadOffset()
						a.changed()
					}
				})
				a.iconButton(iconArrowRight(), locales.HexGoToOffset(), false).Disabled(empty).OnClick(goTo)
			})
		})
		ui.Box().Key("find").Style(style.Grow(1), style.MinWidth(65)).Children(func() {
			var input ui.Element
			query := ui.NewSignal(h.query)
			a.mediaField(func() bool { return input.Focused() }, 4).Children(func() {
				in := ui.TextInputBase(query).Placeholder(locales.HexFind())
				h.findInput = in
				input = a.textKeys(in.Element).Key("hex-find").Label(locales.HexFind()).Style(style.Grow(1), style.MinWidth(0), style.FontSize(12.5))
				if h.wantFind {
					h.wantFind = false
					input.AutoFocus()
					in.SetTextSelection(0, utf8.RuneCountInString(h.query))
				}
				in.OnChange(func() {
					h.query = query.Peek()
					h.cancelFind()
					h.lastQuery, h.message = "", ""
					if len(h.query) > hexQueryLimit {
						h.query = ""
						query.Set("")
						h.message = locales.HexPatternLimit()
					}
					a.changed()
				}).OnSubmit(func() {
					if !empty() {
						a.searchHex(h)
						a.changed()
					}
				}).OnTextKey(func(ev ui.TextKey) bool {
					if ev.Key != ui.KeyEscape {
						return false
					}
					h.cancelFind()
					v.focus()
					a.changed()
					return true
				})
			})
		})
		ui.Show(func() bool { a.uiChanges(); return h.asHex }, func() {
			a.hexModeButton(h, locales.HexMode())
		}, func() { a.hexModeButton(h, locales.HexASCII()) })
		ui.Show(func() bool { a.uiChanges(); return h.finding != nil }, func() {
			a.iconButton(iconX(), locales.HexCancelSearch(), false).Style(style.NoShrink(true)).OnClick(func() {
				h.cancelFind()
				a.changed()
			})
		}, func() {
			a.iconButton(iconSearch(), locales.HexFindNext(), false).Style(style.NoShrink(true)).
				Disabled(func() bool { return empty() || h.query == "" }).OnClick(func() { a.searchHex(h); a.changed() })
		})
		a.iconButton(iconCopy(), locales.HexCopy(), false).Style(style.NoShrink(true)).
			Disabled(func() bool { return empty() || h.copying != nil }).OnClick(func() { a.copyHex(h); a.changed() })
	})
}

func (a *app) hexModeButton(h *hexViewer, label string) {
	a.barButton("hex-mode", label).Tooltip(locales.HexSearchMode()).Style(style.NoShrink(true)).OnClick(func() {
		h.asHex = !h.asHex
		h.cancelFind()
		h.lastQuery, h.message = "", ""
		a.changed()
	})
}

func (a *app) hexGrid(v *viewer, file *mediaFile) {
	h := v.hex
	size := file.size
	count := int(min((size-1)/media.HexBytesPerRow+1, int64(int(^uint(0)>>1))))
	digits := max(8, len(strconv.FormatInt(size-1, 16)))
	font, fontSize := a.font.family, min(13, a.font.size)
	charW := ui.ShapeText("0", style.Of(style.Font(font), style.FontSize(fontSize), style.FontFeatures("tnum")), 0).Width
	cols := []ui.TableColumn{
		{ID: "offset", Title: locales.HexOffset(), Width: max(90, charW*float32(digits+2)+20), Fixed: true},
		{ID: "hex", Title: locales.HexBytes(), Width: charW*47 + 20, Fixed: true},
		{ID: "ascii", Title: locales.HexASCII(), MinWidth: charW*16 + 20, Fixed: true},
	}
	ctx, pages := h.ctx, h.pages
	monospace := style.Of(style.Font(font), style.FontSize(fontSize), style.FontFeatures("tnum"), style.SingleLine(true))
	const rowHeight = 32
	ui.Box().Style(style.Width(style.Fill), style.Grow(1), style.MinHeight(0)).Children(func() {
		grid := ui.Table(h.list.items(count, nil), func(i int) int { return i }, cols, func(i, col int) {
			start := int64(i) * media.HexBytesPerRow
			if col == 0 {
				ui.Textf("0x%0*X", digits, start).Style(monospace, style.TextColor(func() style.Color { a.uiChanges(); return a.pal.gutterNow }))
				return
			}
			row, err := pages.Row(int64(i))
			if err != nil {
				a.post(func() {
					if h.ctx == ctx && ctx.Err() == nil {
						h.cancelFind()
						h.cancelCopy()
						h.stop()
						h.file.release()
						h.file, h.pages, h.err = nil, nil, err
					}
				})
				return
			}
			ascii := col == 2
			width := charW
			if !ascii {
				width *= 3
			}
			line := ui.Spans(func() []ui.Span {
				a.uiChanges()
				return hexRowSpans(h, a.pal, start, row, ascii)
			}).Style(monospace, style.TextColor(func() style.Color { a.uiChanges(); return a.pal.text }))
			line.OnPointer(func(ev ui.PointerEvent) {
				if ev.Kind == ui.PointerPress && ev.Button == 0 && len(row) > 0 {
					at := start + int64(clampInt(int(ev.X/max(width, 1)), 0, len(row)-1))
					h.selectByte(at, ev.Mods&ui.Shift != 0)
					v.focus()
					a.changed()
				}
			})
		}).Style(style.Grow(1)).Label(locales.HexViewer()).RowHeight(rowHeight).
			CellMenu(func(m *ui.Menu, _, _ int) { m.Item(locales.HexCopy()).OnClick(func() { a.copyHex(h); a.changed() }) })
		grid.Element.Key("hex-grid")
		v.retainPane(grid.Rows.Element)
		h.list.bind(grid.Rows, rowHeight, nil)
		a.takeMediaKeys(grid.Rows.Element, func(ev ui.InputEvent) bool { return a.hexInput(v, ev) })
		ui.Show(grid.Rows.Focused, func() {
			ui.Shortcut(ui.Cmd, ui.KeyA, func() {
				a.hexInput(v, ui.InputEvent{Kind: ui.InputKeyDown, Mods: ui.Cmd, Key: ui.KeyA})
				a.changed()
			})
		})
	})
}

// takeMediaKeys gives a media table its pane shortcuts and enables Copy
// from the Edit menu, which takes Command+C before the window on macOS.
func (a *app) takeMediaKeys(rows ui.Element, input func(ui.InputEvent) bool) {
	a.takeKeys(rows, placeViewer, func(ev ui.InputEvent) bool {
		if input(ev) {
			a.changed()
			return true
		}
		return false
	})
	ui.Show(rows.Focused, func() {
		ui.Shortcut(ui.Cmd, ui.KeyC, func() {
			if input(ui.InputEvent{Kind: ui.InputCommand, Text: "copy"}) {
				a.changed()
			}
		})
	})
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
			span.Style = style.TextBackground(p.selection)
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
	h.list.ScrollTo(int(h.caret/media.HexBytesPerRow), 0)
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
	h.list.ScrollTo(int(at/media.HexBytesPerRow), style.Center)
	v.focus()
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
				h.list.ScrollTo(int(at/media.HexBytesPerRow), style.Center)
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
		a.services.Clipboard().SetText(value)
	})
}
