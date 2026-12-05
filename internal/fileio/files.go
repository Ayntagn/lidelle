// Package fileio reads stable file versions and stages atomic replacements.
package fileio

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"errors"
	"fmt"
	"hash"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"sync"
)

var (
	ErrChanged  = errors.New("file changed on disk")
	ErrTooLarge = errors.New("file exceeds the read limit")
)

const TempPrefix = ".mayoi-write-"

const ioBlockSize = 128 << 10

var copyBlocks = sync.Pool{New: func() any { return new([ioBlockSize]byte) }}
var writeBuffers = sync.Pool{New: func() any { return bufio.NewWriterSize(io.Discard, ioBlockSize) }}

type Fingerprint struct {
	Exists  bool
	Size    int64
	Mode    fs.FileMode
	ModTime int64
	Digest  [sha256.Size]byte
}

// Open opens a regular file and checks that the descriptor and path agree.
func Open(path string) (*os.File, fs.FileInfo, error) {
	before, err := os.Stat(path)
	if err != nil {
		return nil, nil, err
	}
	if !before.Mode().IsRegular() {
		return nil, nil, fmt.Errorf("%s: expected a regular file", path)
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	opened, err := f.Stat()
	if err != nil {
		f.Close()
		return nil, nil, err
	}
	if !SameVersion(before, opened) {
		f.Close()
		return nil, nil, fmt.Errorf("%s: %w", path, ErrChanged)
	}
	return f, opened, nil
}

func SameVersion(a, b fs.FileInfo) bool {
	return os.SameFile(a, b) && a.Size() == b.Size() && a.Mode() == b.Mode() &&
		a.ModTime().Equal(b.ModTime()) && sameChangeTime(a, b)
}

func CheckVersion(path string, f *os.File, before fs.FileInfo) error {
	after, err := f.Stat()
	if err != nil {
		return err
	}
	atPath, err := os.Stat(path)
	if errors.Is(err, fs.ErrNotExist) {
		return fmt.Errorf("%s: %w", path, ErrChanged)
	}
	if err != nil {
		return err
	}
	if !SameVersion(before, after) || !SameVersion(after, atPath) {
		return fmt.Errorf("%s: %w", path, ErrChanged)
	}
	return nil
}

// Version combines a content fingerprint with an identity check that can be
// repeated cheaply just before committing a staged write.
type Version struct {
	Fingerprint
	path string
	info fs.FileInfo
}

func Inspect(ctx context.Context, path string) (Version, error) {
	return inspect(ctx, path, true)
}

// InspectStamp captures a file identity for a before-rename check without reading it.
func InspectStamp(ctx context.Context, path string) (Version, error) {
	return inspect(ctx, path, false)
}

func inspect(ctx context.Context, path string, digest bool) (Version, error) {
	if err := ctx.Err(); err != nil {
		return Version{}, err
	}
	if !digest {
		info, err := os.Lstat(path)
		if errors.Is(err, fs.ErrNotExist) {
			return Version{path: path}, nil
		}
		if err != nil {
			return Version{}, err
		}
		if !info.Mode().IsRegular() && info.Mode().Type() != fs.ModeSymlink {
			return Version{}, fmt.Errorf("%s: expected a regular file", path)
		}
		return Version{Fingerprint: fingerprint(info, nil), path: path, info: info}, nil
	}
	version, err := readVersion(ctx, path)
	if errors.Is(err, fs.ErrNotExist) {
		return Version{path: path}, nil
	}
	return version, err
}

func (v Version) Info() fs.FileInfo { return v.info }

func (v Version) Check() error {
	info, err := os.Lstat(v.path)
	if !v.Exists && errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if errors.Is(err, fs.ErrNotExist) || err == nil && (!v.Exists || !SameVersion(info, v.info)) {
		return fmt.Errorf("%s: %w", v.path, ErrChanged)
	}
	return err
}

func readVersion(ctx context.Context, path string) (Version, error) {
	if err := ctx.Err(); err != nil {
		return Version{}, err
	}
	f, before, err := Open(path)
	if err != nil {
		return Version{}, err
	}
	defer f.Close()
	h := sha256.New()
	n, err := Copy(ctx, h, io.LimitReader(f, before.Size()))
	if err != nil {
		return Version{}, err
	}
	if n != before.Size() {
		return Version{}, fmt.Errorf("%s: %w", path, ErrChanged)
	}
	if err := CheckVersion(path, f, before); err != nil {
		return Version{}, err
	}
	return Version{Fingerprint: fingerprint(before, h), path: path, info: before}, nil
}

func fingerprint(info fs.FileInfo, h hash.Hash) Fingerprint {
	fp := Fingerprint{Exists: true, Size: info.Size(), Mode: info.Mode(), ModTime: info.ModTime().UnixNano()}
	if h != nil {
		h.Sum(fp.Digest[:0])
	}
	return fp
}

// Copy observes cancellation between chunks.
func Copy(ctx context.Context, dst io.Writer, src io.Reader) (int64, error) {
	block := copyBlocks.Get().(*[ioBlockSize]byte)
	defer copyBlocks.Put(block)
	return io.CopyBuffer(dst, contextReader{ctx: ctx, reader: src}, block[:])
}

type contextReader struct {
	ctx    context.Context
	reader io.Reader
}

func (r contextReader) Read(p []byte) (int, error) {
	if err := r.ctx.Err(); err != nil {
		return 0, err
	}
	return r.reader.Read(p)
}

type Staged struct {
	path, temp  string
	fingerprint Fingerprint
	info        fs.FileInfo
}

// Stage writes and syncs a temporary file in the target directory. Close
// removes the temporary file if it has not been committed.
func Stage(ctx context.Context, path string, perm fs.FileMode, write func(io.Writer) error) (*Staged, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	f, err := os.CreateTemp(filepath.Dir(path), TempPrefix+"*")
	if err != nil {
		return nil, err
	}
	return stageFile(ctx, path, f, perm, -1, true, true, write)
}

// StageClone creates a copy-on-write sibling and writes only its changed suffix.
// Its identity describes the new bytes; the existing prefix was already validated
// by the caller before cloning and is never read or materialized by this stage.
func StageClone(ctx context.Context, path string, source Version, prefix, size int64, write func(io.Writer) error) (*Staged, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	original, info, err := Open(source.path)
	if err != nil {
		return nil, err
	}
	defer original.Close()
	if !SameVersion(info, source.info) {
		return nil, ErrChanged
	}
	temp := filepath.Join(filepath.Dir(path), TempPrefix+rand.Text())
	if err := CloneFileDescriptor(original.Fd(), temp); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(temp, os.O_WRONLY, 0)
	if err != nil {
		os.Remove(temp)
		return nil, err
	}
	if _, err := f.Seek(prefix, io.SeekStart); err != nil {
		f.Close()
		os.Remove(temp)
		return nil, err
	}
	perm := source.Mode.Perm()
	changePerm := source.Mode != perm
	return stageFile(ctx, path, f, perm, size, changePerm, size < source.Size, write)
}

func stageFile(ctx context.Context, path string, f *os.File, perm fs.FileMode, finalSize int64, chmod, truncate bool, write func(io.Writer) error) (*Staged, error) {
	stage := &Staged{path: path, temp: f.Name()}
	ready := false
	defer func() {
		f.Close()
		if !ready {
			stage.Close()
		}
	}()
	var h hash.Hash
	if finalSize < 0 {
		h = sha256.New()
	}
	buffer := writeBuffers.Get().(*bufio.Writer)
	buffer.Reset(diskWriter{ctx: ctx, file: f, digest: h})
	defer func() {
		buffer.Reset(io.Discard)
		writeBuffers.Put(buffer)
	}()
	w := contextWriter{ctx: ctx, writer: buffer}
	if err := write(w); err != nil {
		return nil, err
	}
	if err := buffer.Flush(); err != nil {
		return nil, err
	}
	if finalSize >= 0 && truncate {
		if err := f.Truncate(finalSize); err != nil {
			return nil, err
		}
	}
	if chmod {
		if err := f.Chmod(perm.Perm()); err != nil {
			return nil, err
		}
	}
	if err := f.Sync(); err != nil {
		return nil, err
	}
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if finalSize >= 0 && info.Size() != finalSize {
		return nil, io.ErrShortWrite
	}
	if err := f.Close(); err != nil {
		return nil, err
	}
	stage.fingerprint, stage.info = fingerprint(info, h), info
	ready = true
	return stage, nil
}

type contextWriter struct {
	ctx    context.Context
	writer *bufio.Writer
}

func (w contextWriter) Write(p []byte) (int, error) {
	if err := w.ctx.Err(); err != nil {
		return 0, err
	}
	return w.writer.Write(p)
}

func (w contextWriter) WriteString(s string) (int, error) {
	if err := w.ctx.Err(); err != nil {
		return 0, err
	}
	return w.writer.WriteString(s)
}

type diskWriter struct {
	ctx    context.Context
	file   *os.File
	digest hash.Hash
}

func (w diskWriter) Write(p []byte) (int, error) {
	if err := w.ctx.Err(); err != nil {
		return 0, err
	}
	n, err := w.file.Write(p)
	if w.digest != nil && n > 0 {
		w.digest.Write(p[:n])
	}
	return n, err
}

// Fingerprint describes exactly the bytes written to the temporary file.
func (s *Staged) Fingerprint() Fingerprint { return s.fingerprint }

func (s *Staged) Info() fs.FileInfo { return s.info }

// Commit revalidates the caller's baseline immediately before Rename.
func (s *Staged) Commit(ctx context.Context, check func() error) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	if check != nil {
		if err := check(); err != nil {
			return err
		}
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	if err := os.Rename(s.temp, s.path); err != nil {
		return err
	}
	s.temp = ""
	return nil
}

func (s *Staged) Close() {
	if s.temp != "" {
		os.Remove(s.temp)
		s.temp = ""
	}
}

func AtomicWrite(ctx context.Context, path string, perm fs.FileMode, write func(io.Writer) error, check func() error) error {
	stage, err := Stage(ctx, path, perm, write)
	if err != nil {
		return err
	}
	defer stage.Close()
	return stage.Commit(ctx, check)
}
