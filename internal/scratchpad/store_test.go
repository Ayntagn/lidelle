package scratchpad

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"testing"

	"lidelle/internal/fileio"
)

func TestStoreCreatesPrivateDraftOnSave(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "user data")
	path := filepath.Join(dir, "scratchpad.txt")
	store, body, err := Open(path)
	if err != nil || body != "" {
		t.Fatalf("open: %q, %v", body, err)
	}
	if _, err := os.Stat(dir); !errors.Is(err, fs.ErrNotExist) {
		t.Fatalf("open created the data directory: %v", err)
	}
	draft := "草稿\n下書き 🌱\n"
	if err := store.Save(draft); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if runtime.GOOS != "windows" && info.Mode().Perm() != 0o600 {
		t.Errorf("draft mode = %o", info.Mode().Perm())
	}
	store.Close()
	reopened, body, err := Open(path)
	if err != nil || body != draft {
		t.Fatalf("reopen: %q, %v", body, err)
	}
	defer reopened.Close()
	if err := reopened.Save(draft + "after reopening"); err != nil {
		t.Fatal(err)
	}
	if err := reopened.Save(""); err != nil {
		t.Fatalf("save after atomic replacement: %v", err)
	}
}

func TestStoreRejectsExternalChange(t *testing.T) {
	path := filepath.Join(t.TempDir(), "scratchpad.txt")
	store, _, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.Save("first"); err != nil {
		t.Fatal(err)
	}
	info, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("other"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(path, info.ModTime(), info.ModTime()); err != nil {
		t.Fatal(err)
	}
	if err := store.Save("from the draft"); !errors.Is(err, fileio.ErrChanged) {
		t.Fatalf("saved over changed version: %v", err)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "other" {
		t.Fatalf("external version = %q, %v", data, err)
	}
}

func TestStoreSingleWriterAndRetry(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "data")
	path := filepath.Join(dir, "scratchpad.txt")
	var stores []*Store
	var mu sync.Mutex
	var opens sync.WaitGroup
	for range 12 {
		opens.Go(func() {
			store, _, err := Open(path)
			mu.Lock()
			defer mu.Unlock()
			switch {
			case err == nil:
				stores = append(stores, store)
			case !errors.Is(err, ErrOpen):
				t.Errorf("concurrent open: %v", err)
			}
		})
	}
	opens.Wait()
	if len(stores) != 1 {
		t.Fatalf("got %d writers", len(stores))
	}
	store := stores[0]
	defer store.Close()
	if err := os.WriteFile(dir, []byte("blocked"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := store.Save("draft"); err == nil {
		t.Fatal("save through a blocked directory")
	}
	if err := os.Remove(dir); err != nil {
		t.Fatal(err)
	}
	if err := store.Save("draft"); err != nil {
		t.Fatalf("retry: %v", err)
	}
}

func TestStoreLimitsPreserveDisk(t *testing.T) {
	path := filepath.Join(t.TempDir(), "scratchpad.txt")
	large := strings.Repeat("x", MaxBytes+1)
	if err := os.WriteFile(path, []byte(large), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := Open(path); !errors.Is(err, fileio.ErrTooLarge) {
		t.Fatalf("opened an oversized draft: %v", err)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != large {
		t.Fatalf("oversized draft changed: %d bytes, %v", len(data), err)
	}
	if err := os.WriteFile(path, []byte("keep"), 0o600); err != nil {
		t.Fatal(err)
	}
	store, _, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.Save(large); !errors.Is(err, fileio.ErrTooLarge) {
		t.Fatalf("saved an oversized draft: %v", err)
	}
	if data, err := os.ReadFile(path); err != nil || string(data) != "keep" {
		t.Fatalf("previous draft = %q, %v", data, err)
	}
}
