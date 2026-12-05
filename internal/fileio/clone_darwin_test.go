package fileio

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
)

func TestStageCloneWritesSuffixAndTruncates(t *testing.T) {
	path := filepath.Join(t.TempDir(), "document")
	original := bytes.Repeat([]byte("original APFS prefix\r\n"), 1<<16)
	if err := os.WriteFile(path, original, 0o640); err != nil {
		t.Fatal(err)
	}
	before, err := InspectStamp(t.Context(), path)
	if err != nil {
		t.Fatal(err)
	}
	prefix := int64(len(original) - 256)
	suffix := []byte("new suffix\r\n")
	stage, err := StageClone(t.Context(), path, before, prefix, prefix+int64(len(suffix)), func(w io.Writer) error {
		_, err := w.Write(suffix)
		return err
	})
	if errors.Is(err, syscall.ENOTSUP) || errors.Is(err, syscall.EXDEV) {
		t.Skipf("copy-on-write unavailable: %v", err)
	}
	if err != nil {
		t.Fatal(err)
	}
	defer stage.Close()
	if err := stage.Commit(t.Context(), before.Check); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(path)
	if err != nil || int64(len(got)) != prefix+int64(len(suffix)) ||
		!bytes.Equal(got[:prefix], original[:prefix]) || !bytes.Equal(got[prefix:], suffix) {
		t.Fatalf("cloned save = %d bytes, %v", len(got), err)
	}
	after, err := os.Stat(path)
	if err != nil || after.Mode().Perm() != before.Mode.Perm() || os.SameFile(after, before.Info()) {
		t.Fatalf("rename did not atomically replace the original: %v", err)
	}
}
