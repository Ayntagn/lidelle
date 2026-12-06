// Package scratchpad stores the user's shared plain-text draft.
package scratchpad

import (
	"context"
	"crypto/sha256"
	"errors"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"unicode/utf8"

	"lidelle/internal/fileio"
)

const MaxBytes = 128 << 10

var (
	ErrOpen    = errors.New("scratchpad is already open")
	ErrNotText = errors.New("scratchpad must contain UTF-8 text")
)

var writers struct {
	sync.Mutex
	paths map[string]bool
}

// Store holds the disk version seen by the one window editing a path.
// Its caller serializes Save and Close.
type Store struct {
	path string
	base revision
}

type revision struct {
	info   fs.FileInfo
	digest [sha256.Size]byte
}

// Open reserves the draft for editing. A missing draft starts empty.
func Open(path string) (*Store, string, error) {
	path, err := filepath.Abs(path)
	if err != nil {
		return nil, "", err
	}
	writers.Lock()
	if writers.paths[path] {
		writers.Unlock()
		return nil, "", ErrOpen
	}
	if writers.paths == nil {
		writers.paths = make(map[string]bool)
	}
	writers.paths[path] = true
	writers.Unlock()

	s := &Store{path: path}
	body, rev, err := read(path)
	if err != nil {
		s.Close()
		return nil, "", err
	}
	s.base = rev
	return s, body, nil
}

func read(path string) (string, revision, error) {
	version, err := fileio.InspectStamp(context.Background(), path)
	if err != nil || !version.Exists {
		return "", revision{}, err
	}
	if !version.Info().Mode().IsRegular() {
		return "", revision{}, ErrNotText
	}
	if version.Size > MaxBytes {
		return "", revision{}, fileio.ErrTooLarge
	}
	f, info, err := fileio.Open(path)
	if err != nil {
		return "", revision{}, err
	}
	defer f.Close()
	if !fileio.SameVersion(info, version.Info()) {
		return "", revision{}, fileio.ErrChanged
	}
	data, err := io.ReadAll(io.LimitReader(f, MaxBytes+1))
	if err != nil {
		return "", revision{}, err
	}
	body := string(data)
	if err := checkText(body); err != nil {
		return "", revision{}, err
	}
	if err := version.Check(); err != nil {
		return "", revision{}, err
	}
	return body, revision{info, sha256.Sum256(data)}, nil
}

func checkText(text string) error {
	switch {
	case len(text) > MaxBytes:
		return fileio.ErrTooLarge
	case !utf8.ValidString(text) || strings.ContainsRune(text, 0):
		return ErrNotText
	}
	return nil
}

// Save atomically replaces the draft if it still has the version opened
// or last saved by this writer.
func (s *Store) Save(text string) error {
	if s.path == "" {
		return fs.ErrClosed
	}
	if err := checkText(text); err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.path), 0o700); err != nil {
		return err
	}
	ctx := context.Background()
	stage, err := fileio.Stage(ctx, s.path, 0o600, func(w io.Writer) error {
		_, err := io.WriteString(w, text)
		return err
	})
	if err != nil {
		return err
	}
	defer stage.Close()
	if err := stage.Commit(ctx, s.checkVersion); err != nil {
		return err
	}
	s.base = revision{stage.Info(), stage.Fingerprint().Digest}
	return nil
}

func (s *Store) checkVersion() error {
	_, current, err := read(s.path)
	if errors.Is(err, fileio.ErrTooLarge) || errors.Is(err, ErrNotText) {
		return fileio.ErrChanged
	}
	if err != nil {
		return err
	}
	before, now := s.base.info, current.info
	if before == nil && now == nil {
		return nil
	}
	// Renaming our staged file changes its ctime on some systems. Compare
	// the inode, mtime, permissions, and contents across that rename.
	if before == nil || now == nil || !os.SameFile(before, now) || before.Mode() != now.Mode() ||
		!before.ModTime().Equal(now.ModTime()) || s.base.digest != current.digest {
		return fileio.ErrChanged
	}
	return nil
}

func (s *Store) Close() {
	if s.path == "" {
		return
	}
	writers.Lock()
	delete(writers.paths, s.path)
	if len(writers.paths) == 0 {
		writers.paths = nil
	}
	writers.Unlock()
	s.path, s.base = "", revision{}
}
