package pagedtext

import (
	"bytes"
	"context"
	"crypto/sha256"
	"errors"
	"io"

	"lidelle/internal/fileio"
	"lidelle/internal/kernel/text"
)

// OpenReader captures an edited revision, excluding its UTF-8 BOM. The
// caller owns the reader and may stream it after the document is closed.
func (p *Paged) OpenReader(ctx context.Context) (io.ReadSeekCloser, uint64, error) {
	if err := ctx.Err(); err != nil {
		return nil, 0, err
	}
	c, err := p.capture()
	if err != nil {
		return nil, 0, err
	}
	return &pageReader{pageCapture: c, ctx: ctx}, c.version, nil
}

// WriteTo writes the captured text in its disk format without flattening it.
func (p *Paged) WriteTo(ctx context.Context, w io.Writer) error {
	c, err := p.capture()
	if err != nil {
		return err
	}
	defer c.Close()
	return c.write(ctx, w, 0)
}

// Materialize is for an explicit request to load the full buffer. The limit
// bounds both the allocation and the largest compatible legacy buffer.
func (p *Paged) Materialize(ctx context.Context, limit int64) ([]byte, uint64, error) {
	c, err := p.capture()
	if err != nil {
		return nil, 0, err
	}
	defer c.Close()
	data, err := c.materialize(ctx, limit)
	return data, c.version, err
}

type pageReader struct {
	*pageCapture
	ctx    context.Context
	offset int64
}

func (r *pageReader) Read(dst []byte) (int, error) {
	if r.pageCapture == nil {
		return 0, ErrNotOpen
	}
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	if err := r.source.check(); err != nil {
		return 0, err
	}
	n, err := r.state.readAt(r.source.reader, dst, r.offset)
	r.offset += int64(n)
	if versionErr := r.source.check(); versionErr != nil {
		return 0, versionErr
	}
	return n, err
}

func (r *pageReader) Close() error {
	if r.pageCapture == nil {
		return nil
	}
	err := r.pageCapture.Close()
	r.pageCapture = nil
	return err
}

func (r *pageReader) Seek(offset int64, whence int) (int64, error) {
	if r.pageCapture == nil {
		return 0, ErrNotOpen
	}
	switch whence {
	case io.SeekStart:
	case io.SeekCurrent:
		offset += r.offset
	case io.SeekEnd:
		offset += r.state.length()
	default:
		return r.offset, ErrPageRange
	}
	if offset < 0 || offset > r.state.length() {
		return r.offset, ErrPageRange
	}
	r.offset = offset
	return offset, nil
}

func (c *pageCapture) materialize(ctx context.Context, limit int64) ([]byte, error) {
	if limit >= 0 && c.state.size() > limit {
		return nil, fileio.ErrTooLarge
	}
	var data bytes.Buffer
	size := c.state.size()
	if int64(int(size)) != size {
		return nil, fileio.ErrTooLarge
	}
	data.Grow(int(size))
	if err := c.write(ctx, &data, 0); err != nil {
		return nil, err
	}
	return data.Bytes(), nil
}

func (c *pageCapture) write(ctx context.Context, w io.Writer, from int64) error {
	return c.writeSpan(ctx, w, from, c.state.size())
}

func (c *pageCapture) writeSpan(ctx context.Context, w io.Writer, from, to int64) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := c.source.check(); err != nil {
		return err
	}
	if from < c.state.start() {
		if _, err := io.WriteString(w, fileBOM[from:min(to, c.state.start())]); err != nil {
			return err
		}
		from = c.state.start()
	}
	remaining := to - from
	from -= c.state.start()
	if c.state.forced {
		if from != 0 {
			return ErrPageRange
		}
		reader := &rawPieceReader{state: c.state, reader: c.source.reader}
		if err := writeEndings(ctx, w, reader, c.state.meta.LineEnding); err != nil {
			return err
		}
		return c.source.check()
	}
	index, local := c.state.pieceAt(from)
	for _, piece := range c.state.pieces[index:] {
		if remaining <= 0 {
			break
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		length := min(piece.length-local, remaining)
		if piece.added == "" {
			r := io.NewSectionReader(c.source.reader, piece.start+local, length)
			if _, err := fileio.Copy(ctx, w, r); err != nil {
				return err
			}
		} else if _, err := io.WriteString(w, piece.added[local:local+length]); err != nil {
			return err
		}
		remaining -= length
		local = 0
	}
	return c.source.check()
}

type rawPieceReader struct {
	state  *pieceState
	reader io.ReaderAt
	offset int64
}

func (r *rawPieceReader) Read(dst []byte) (int, error) {
	n, err := r.state.readAt(r.reader, dst, r.offset)
	r.offset += int64(n)
	return n, err
}

func writeEndings(ctx context.Context, w io.Writer, r io.Reader, ending text.LineEnding) error {
	replacement := "\n"
	switch ending {
	case text.CRLF:
		replacement = "\r\n"
	case text.CR:
		replacement = "\r"
	}
	input := indexBuffers.Get().(*indexBuffer)
	defer indexBuffers.Put(input)
	afterCR := false
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		n, err := r.Read(input[:])
		segment := input[:n]
		if afterCR && n > 0 && segment[0] == '\n' {
			segment = segment[1:]
		}
		afterCR = n > 0 && input[n-1] == '\r'
		for len(segment) > 0 {
			found := bytes.IndexAny(segment, "\r\n")
			if found < 0 {
				if _, err := w.Write(segment); err != nil {
					return err
				}
				break
			}
			if _, err := w.Write(segment[:found]); err != nil {
				return err
			}
			if _, err := io.WriteString(w, replacement); err != nil {
				return err
			}
			skip := found + 1
			if segment[found] == '\r' && skip < len(segment) && segment[skip] == '\n' {
				skip++
			}
			segment = segment[skip:]
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

func (c *pageCapture) commonPrefix() int64 {
	a, b := c.disk, c.state
	if a == nil || a.forced || b.forced || a.start() != b.start() {
		return 0
	}
	prefix := a.start()
	var ai, bi int
	var aoff, boff int64
	for ai < len(a.pieces) && bi < len(b.pieces) {
		first, second := a.pieces[ai], b.pieces[bi]
		n := min(first.length-aoff, second.length-boff)
		if first.slice(aoff, aoff+n) != second.slice(boff, boff+n) {
			break
		}
		prefix += n
		aoff += n
		boff += n
		if aoff == first.length {
			ai++
			aoff = 0
		}
		if boff == second.length {
			bi++
			boff = 0
		}
	}
	return prefix
}

// The existing suffix can stay in a clone only when its physical offset
// stays the same. Forced line endings may change every physical offset.
func (c *pageCapture) commonSuffix(prefix int64) int64 {
	a, b := c.disk, c.state
	if a == nil || a.forced || b.forced || a.start() != b.start() || a.size() != b.size() {
		return 0
	}
	limit := b.size() - max(prefix, b.start())
	var suffix int64
	for suffix < limit {
		last := b.length() - suffix - 1
		ai, aoff := a.pieceAt(last)
		bi, boff := b.pieceAt(last)
		n := min(aoff+1, boff+1, limit-suffix)
		if a.pieces[ai].slice(aoff+1-n, aoff+1) != b.pieces[bi].slice(boff+1-n, boff+1) {
			break
		}
		suffix += n
	}
	return suffix
}

func (c *pageCapture) diskDigest(ctx context.Context) ([sha256.Size]byte, error) {
	var digest [sha256.Size]byte
	if c.disk == nil {
		return digest, ErrDiskConflict
	}
	base := *c
	base.state = base.disk
	hash := sha256.New()
	if err := base.write(ctx, hash, 0); err != nil {
		return digest, err
	}
	hash.Sum(digest[:0])
	return digest, nil
}

func stagePage(ctx context.Context, target string, actual fileio.Version, c *pageCapture, clone bool) (*fileio.Staged, error) {
	perm := actual.Mode.Perm()
	if !actual.Exists {
		perm = 0o644
	}
	if clone {
		prefix := c.commonPrefix()
		suffix := c.commonSuffix(prefix)
		size := c.state.size()
		if kept := prefix + suffix; kept > 0 && kept >= actual.Size-actual.Size/3 {
			staged, err := fileio.StageClone(ctx, target, actual, prefix, size, func(w io.Writer) error {
				return c.writeSpan(ctx, w, prefix, size-suffix)
			})
			if err == nil || ctx.Err() != nil {
				return staged, err
			}
			// A filesystem that cannot clone still gets the same atomic write.
			if err := actual.Check(); err != nil {
				return nil, err
			}
		}
	}
	return fileio.Stage(ctx, target, perm, func(w io.Writer) error {
		return c.write(ctx, w, 0)
	})
}

func matchesPagedDisk(ctx context.Context, disk fileio.Fingerprint, actual fileio.Version, page *pageCapture) (bool, error) {
	if disk.Exists != actual.Exists || disk.Size != actual.Size || disk.Mode != actual.Mode || disk.ModTime != actual.ModTime {
		return false, nil
	}
	if !disk.Exists || disk.Digest == actual.Digest {
		return true, nil
	}
	if disk.Digest != [sha256.Size]byte{} {
		return false, nil
	}
	digest, err := page.diskDigest(ctx)
	return digest == actual.Digest, err
}
