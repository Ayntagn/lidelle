//go:build darwin && !ios && (arm64 || amd64)

package lidellediff

import (
	_ "embed"
	"os"
	"path/filepath"
	"runtime"
	"sync"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ffi"
)

//go:embed mygo-plugin.json
var manifest []byte

const (
	library    = "lidelle-diff"
	abiVersion = 1
)

var (
	loadOnce sync.Once
	native   myersFunc
)

func loadMyers() myersFunc {
	loadOnce.Do(func() { native = bindMyers() })
	return native
}

func bindMyers() myersFunc {
	lib := ffi.New(library, manifest)
	if mygo.App.IsPackaged() {
		// ffi also accepts overrides and files beside the executable. A
		// packaged app only trusts its own signed resource.
		if !bundledLibrary(lib) {
			return nil
		}
	} else if _, file, _, ok := runtime.Caller(0); ok && filepath.IsAbs(file) {
		lib.From(filepath.Dir(file))
	}
	var fns struct {
		Version func() uint32 `ffi:"ld_diff_abi_version"`
		Myers   myersFunc     `ffi:"ld_diff_myers"`
	}
	if err := lib.Bind(&fns); err != nil || fns.Version() != abiVersion {
		return nil
	}
	return fns.Myers
}

func bundledLibrary(lib *ffi.Library) bool {
	exe, err := os.Executable()
	if err != nil {
		return false
	}
	exe, err = filepath.EvalSymlinks(exe)
	if err != nil {
		return false
	}
	macOS := filepath.Dir(exe)
	contents := filepath.Dir(macOS)
	if filepath.Base(macOS) != "MacOS" || filepath.Base(contents) != "Contents" {
		return false
	}
	want := filepath.Join(contents, "Resources", "liblidelle-diff.dylib")
	path, err := lib.Path()
	if err != nil || path != want {
		return false
	}
	real, err := filepath.EvalSymlinks(want)
	return err == nil && real == want
}
