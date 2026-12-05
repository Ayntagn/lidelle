package pagedtext

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"unicode/utf8"

	"lidelle/internal/fileio"
	"lidelle/internal/kernel/text"
)

const (
	pageBlockBytes = 32 << 10
	maxWindow      = 32 << 10
	fileBOM        = "\xef\xbb\xbf"
)

var ErrPageRange = errors.New("offset or line outside the paged document")

// Page contains normalized UTF-8 and its physical range in a paged revision.
type Page struct {
	Text       string
	Start, End int64
	EOF        bool
	LineDone   bool

	// Each entry is the normalized offset just after one collapsed CRLF.
	crlf    []uint16
	cr      []uint16
	source  *Paged
	version uint64
}

func (p Page) PhysicalOffset(offset int) (int64, error) {
	if offset < 0 || offset > len(p.Text) || offset != len(p.Text) && !utf8.RuneStart(p.Text[offset]) {
		return 0, ErrPageRange
	}
	extra := sort.Search(len(p.crlf), func(i int) bool { return int(p.crlf[i]) > offset })
	return p.Start + int64(offset+extra), nil
}

func (p Page) LogicalOffset(physical int64) (int, error) {
	if physical < p.Start || physical > p.End {
		return 0, ErrPageRange
	}
	offset := int(physical - p.Start)
	extra := sort.Search(len(p.crlf), func(i int) bool { return int(p.crlf[i])+i >= offset })
	logical := offset - extra
	if extra < len(p.crlf) && int(p.crlf[extra])+extra == offset {
		logical--
	}
	for logical > 0 && logical < len(p.Text) && !utf8.RuneStart(p.Text[logical]) {
		logical--
	}
	return logical, nil
}

type pageSource struct {
	reader io.ReaderAt
	file   *os.File
	stamp  fs.FileInfo // protects a snapshot on platforms that keep its temporary path
	warm   *os.File
	path   string

	mu   sync.Mutex
	refs int
}

func (s *pageSource) acquire() {
	s.mu.Lock()
	s.refs++
	s.mu.Unlock()
}

func (s *pageSource) release() {
	s.mu.Lock()
	s.refs--
	if s.refs == 0 && s.file != nil {
		s.file.Close()
		if s.warm != nil {
			s.warm.Close()
		}
		if s.path != "" {
			os.Remove(s.path)
		}
	}
	s.mu.Unlock()
}

type checkedOriginal struct {
	warm, frozen *os.File
	stamp        fs.FileInfo
}

func (r checkedOriginal) ReadAt(dst []byte, off int64) (int, error) {
	if before, err := r.warm.Stat(); err == nil && fileio.SameVersion(before, r.stamp) {
		n, readErr := r.warm.ReadAt(dst, off)
		if after, err := r.warm.Stat(); err == nil && fileio.SameVersion(before, after) {
			return n, readErr
		}
	}
	return r.frozen.ReadAt(dst, off)
}

func (s *pageSource) check() error {
	if s.stamp == nil {
		return nil
	}
	info, err := s.file.Stat()
	if err == nil && !fileio.SameVersion(info, s.stamp) {
		err = ErrDiskConflict
	}
	return err
}

type textPiece struct {
	start, length int64
	added         string
}

func (p textPiece) slice(start, end int64) textPiece {
	if p.added != "" {
		return textPiece{length: end - start, added: p.added[start:end]}
	}
	return textPiece{start: p.start + start, length: end - start}
}

type pieceState struct {
	pieces []textPiece
	ends   []int64
	meta   text.TextMeta
	forced bool
}

func pieceLayout(pieces []textPiece, meta text.TextMeta, forced bool) *pieceState {
	ends := make([]int64, len(pieces))
	var end int64
	for i, piece := range pieces {
		end += piece.length
		ends[i] = end
	}
	return &pieceState{pieces: pieces, ends: ends, meta: meta, forced: forced}
}

func (s *pieceState) start() int64 {
	if s.meta.BOM {
		return int64(len(fileBOM))
	}
	return 0
}

func (s *pieceState) length() int64 {
	if len(s.ends) == 0 {
		return 0
	}
	return s.ends[len(s.ends)-1]
}

func (s *pieceState) size() int64 { return s.start() + s.length() }

func (s *pieceState) pieceAt(off int64) (index int, local int64) {
	index = sort.Search(len(s.ends), func(i int) bool { return s.ends[i] > off })
	if index != 0 {
		off -= s.ends[index-1]
	}
	return index, off
}

func (s *pieceState) readAt(r io.ReaderAt, dst []byte, off int64) (int, error) {
	if off < 0 || off > s.length() {
		return 0, ErrPageRange
	}
	index, local := s.pieceAt(off)
	n := 0
	for index < len(s.pieces) && len(dst) != 0 {
		piece := s.pieces[index]
		take := min(int64(len(dst)), piece.length-local)
		if piece.added == "" {
			if err := readAt(r, dst[:take], piece.start+local); err != nil {
				return n, err
			}
		} else {
			copy(dst[:take], piece.added[local:local+take])
		}
		dst = dst[take:]
		n += int(take)
		index++
		local = 0
	}
	if len(dst) != 0 {
		return n, io.EOF
	}
	return n, nil
}

// Paged keeps a disk-backed original and an immutable piece table per revision.
// The original's sparse coordinate index is shared across edits and undo.
type Paged struct {
	source *pageSource
	index  *sourceIndex
	saveMu sync.Mutex
	path   string
	stamp  fs.FileInfo

	mu         sync.RWMutex
	state      *pieceState
	saved      *pieceState
	disk       *pieceState
	version    uint64
	prefer     text.LineEnding
	undo       []pageHistory
	redo       []pageHistory
	undoPieces int
	mappings   []pageMapping
	cancel     context.CancelFunc
	indexDone  chan struct{}
	closed     bool
}

func NewPaged(reader io.ReaderAt, size int64) (*Paged, error) {
	if size < 0 {
		return nil, ErrPageRange
	}
	source := &pageSource{reader: reader, refs: 1}
	return newPaged(source, size, text.TextMeta{})
}

func newPaged(source *pageSource, size int64, meta text.TextMeta) (*Paged, error) {
	var start int64
	if size >= int64(len(fileBOM)) {
		var first [len(fileBOM)]byte
		if err := readAt(source.reader, first[:], 0); err != nil {
			return nil, err
		}
		if string(first[:]) == fileBOM {
			start = int64(len(fileBOM))
		}
	}
	meta.BOM = start != 0
	var pieces []textPiece
	if size > start {
		pieces = []textPiece{{start: start, length: size - start}}
	}
	state := pieceLayout(pieces, meta, false)
	index := &sourceIndex{reader: source.reader, start: start, end: size}
	return &Paged{
		source: source, index: index, state: state, saved: state, disk: state,
		prefer: meta.LineEnding, version: 1,
	}, nil
}

// A frozen original protects existing edits against external writes and
// remains readable after the editor's own atomic replacement.
func openPageSource(ctx context.Context, file *os.File, stamp fs.FileInfo, path string) (*pageSource, error) {
	for _, dir := range [2]string{os.TempDir(), filepath.Dir(path)} {
		frozen := filepath.Join(dir, fileio.TempPrefix+"source-"+rand.Text())
		if err := fileio.CloneFileDescriptor(file.Fd(), frozen); err != nil {
			continue
		}
		copied, err := os.Open(frozen)
		os.Remove(frozen)
		if err != nil {
			continue
		}
		return &pageSource{
			reader: checkedOriginal{warm: file, frozen: copied, stamp: stamp},
			file:   copied, warm: file, refs: 1,
		}, nil
	}
	return copyPageSource(ctx, file, stamp)
}

func copyPageSource(ctx context.Context, file *os.File, stamp fs.FileInfo) (*pageSource, error) {
	copyFile, err := os.CreateTemp("", fileio.TempPrefix+"source-*")
	if err != nil {
		return nil, err
	}
	source := &pageSource{reader: copyFile, file: copyFile, path: copyFile.Name(), refs: 1}
	if err := os.Remove(source.path); err == nil {
		source.path = ""
	}
	n, err := fileio.Copy(ctx, copyFile, io.NewSectionReader(file, 0, stamp.Size()))
	if err == nil && n != stamp.Size() {
		err = ErrDiskConflict
	}
	if err == nil && source.path != "" {
		source.stamp, err = copyFile.Stat()
	}
	if err != nil {
		source.release()
		return nil, err
	}
	source.warm = file
	return source, nil
}

func (p *Paged) startIndex() {
	ctx, cancel := context.WithCancel(context.Background())
	p.cancel = cancel
	source, index := p.source, p.index
	p.indexDone = make(chan struct{})
	done := p.indexDone
	source.acquire()
	release := func() {
		source.release()
		close(done)
	}
	if index.startParallel(ctx, release) {
		return
	}
	go func() {
		defer release()
		if source.check() == nil {
			index.build(ctx)
		}
	}()
}

func (p *Paged) Close() {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.closed {
		return
	}
	p.closed = true
	if p.cancel != nil {
		p.cancel()
	}
	p.source.release()
	p.source, p.index = nil, nil
	p.state = &pieceState{}
	p.saved, p.disk = p.state, p.state
	p.undo, p.redo, p.mappings = nil, nil, nil
	p.undoPieces = 0
}

func (p *Paged) Size() int64 {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.state.size()
}

func (p *Paged) BOM() bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return p.state.meta.BOM
}

func (p *Paged) Modified() bool {
	p.mu.RLock()
	defer p.mu.RUnlock()
	return !p.state.sameContent(p.saved)
}

func (s *pieceState) sameContent(other *pieceState) bool {
	return s.meta.BOM == other.meta.BOM && s.meta.LineEnding == other.meta.LineEnding && s.forced == other.forced &&
		len(s.pieces) == len(other.pieces) && (len(s.pieces) == 0 || &s.pieces[0] == &other.pieces[0])
}

func readAt(r io.ReaderAt, dst []byte, off int64) error {
	n, err := r.ReadAt(dst, off)
	if n == len(dst) && (err == nil || errors.Is(err, io.EOF)) {
		return nil
	}
	if err == nil || errors.Is(err, io.EOF) {
		err = io.ErrUnexpectedEOF
	}
	return err
}

type pageCapture struct {
	source  *pageSource
	index   *sourceIndex
	state   *pieceState
	disk    *pieceState
	version uint64
}

func (p *Paged) capture() (*pageCapture, error) {
	p.mu.RLock()
	defer p.mu.RUnlock()
	if p.closed {
		return nil, ErrNotOpen
	}
	p.source.acquire()
	return &pageCapture{source: p.source, index: p.index, state: p.state, disk: p.disk, version: p.version}, nil
}

func (c *pageCapture) Close() error {
	c.source.release()
	return nil
}

func (c *pageCapture) readFull(dst []byte, physical int64) error {
	n, err := c.state.readAt(c.source.reader, dst, physical-c.state.start())
	if n != len(dst) && err == nil {
		err = io.ErrUnexpectedEOF
	}
	return err
}

func (c *pageCapture) precedingBoundary(offset int64) (int64, error) {
	start, size := c.state.start(), c.state.size()
	if offset <= start || offset == size {
		return max(start, offset), nil
	}
	first := max(start, offset-(utf8.UTFMax-1))
	var data [utf8.UTFMax]byte
	if err := c.readFull(data[:offset-first+1], first); err != nil {
		return 0, err
	}
	return first + int64(boundaryIn(data[:offset-first+1], int(offset-first))), nil
}

func (p *Paged) ReadWindow(ctx context.Context, offset int64, limit int) (Page, error) {
	c, err := p.capture()
	if err != nil {
		return Page{}, err
	}
	defer c.Close()
	return p.readWindow(ctx, c, offset, limit, false)
}

// ReadLineSegment reads a bounded portion of the indicated logical line.
func (p *Paged) ReadLineSegment(ctx context.Context, line, relative int64, limit int) (Page, error) {
	c, err := p.capture()
	if err != nil {
		return Page{}, err
	}
	defer c.Close()
	if err := c.source.check(); err != nil {
		return Page{}, err
	}
	start, err := c.offset(ctx, metricLines, line)
	if err != nil {
		return Page{}, err
	}
	if relative < 0 || relative > c.state.size()-start {
		return Page{}, ErrPageRange
	}
	physical, err := c.precedingBoundary(start + relative)
	if err != nil {
		return Page{}, err
	}
	point, err := c.metricAt(ctx, physical)
	if err != nil {
		return Page{}, err
	}
	if point.lines != line {
		return Page{}, ErrPageRange
	}
	return p.readWindow(ctx, c, physical, limit, true)
}

func (p *Paged) readWindow(ctx context.Context, c *pageCapture, offset int64, limit int, oneLine bool) (Page, error) {
	if err := ctx.Err(); err != nil {
		return Page{}, err
	}
	size := c.state.size()
	if offset < 0 || offset > size || limit <= 0 {
		return Page{}, ErrPageRange
	}
	if err := c.source.check(); err != nil {
		return Page{}, err
	}
	start, err := c.precedingBoundary(offset)
	if err != nil {
		return Page{}, err
	}
	requested := start + min(int64(min(limit, maxWindow)), size-start)
	end, err := c.precedingBoundary(requested)
	if err != nil {
		return Page{}, err
	}
	// A tiny window still makes progress across a complete UTF-8 rune or CRLF.
	for end == start && requested < size && requested-start < utf8.UTFMax {
		requested++
		end, err = c.precedingBoundary(requested)
		if err != nil {
			return Page{}, err
		}
	}
	data := make([]byte, end-start)
	if len(data) > 0 {
		if err := c.readFull(data, start); err != nil {
			return Page{}, err
		}
	}
	done := false
	if oneLine {
		if i := bytes.IndexAny(data, "\r\n"); i >= 0 {
			data, end, done = data[:i], start+int64(i), true
		} else if end == size {
			done = true
		} else {
			var next [1]byte
			if err := c.readFull(next[:], end); err != nil {
				return Page{}, err
			}
			done = next[0] == '\r' || next[0] == '\n'
		}
	}
	if err := c.source.check(); err != nil {
		return Page{}, err
	}
	if !utf8.Valid(data) {
		return Page{}, fmt.Errorf("%w near file offset %d", ErrInvalidUTF8, start)
	}
	page := Page{Start: start, End: end, EOF: end == size, LineDone: done, source: p, version: c.version}
	firstCR := bytes.IndexByte(data, '\r')
	if firstCR < 0 {
		page.Text = string(data)
		return page, nil
	}
	var normalized strings.Builder
	normalized.Grow(len(data))
	normalized.Write(data[:firstCR])
	for i := firstCR; i < len(data); i++ {
		if data[i] != '\r' {
			normalized.WriteByte(data[i])
			continue
		}
		normalized.WriteByte('\n')
		if i+1 < len(data) && data[i+1] == '\n' {
			page.crlf = append(page.crlf, uint16(normalized.Len()))
			i++
		} else {
			page.cr = append(page.cr, uint16(normalized.Len()))
		}
	}
	page.Text = normalized.String()
	return page, nil
}

func boundaryIn(data []byte, offset int) int {
	if offset == len(data) || offset == 0 {
		return offset
	}
	if data[offset] == '\n' && data[offset-1] == '\r' {
		return offset - 1
	}
	for offset > 0 && !utf8.RuneStart(data[offset]) {
		offset--
	}
	return offset
}
