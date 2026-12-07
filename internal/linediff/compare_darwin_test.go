//go:build darwin && !ios && (arm64 || amd64)

package linediff

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"lidelle/internal/native/lidellediff"
)

func TestComparisonRecoversDenseHunks(t *testing.T) {
	if _, ok := lidellediff.Myers(nil, nil); !ok {
		t.Skip("native diff library unavailable")
	}
	a, b := make([]string, 50_002), make([]string, 50_002)
	a[0], b[0], a[len(a)-1], b[len(b)-1] = "start", "start", "end", "end"
	for i := 1; i < len(a)-1; i++ {
		a[i] = strconv.Itoa(i)
		b[i] = a[i]
		if (i-1)%5 == 0 {
			b[i] = "edit " + a[i]
		}
	}
	hs := CompareHunks(a, b)
	if len(hs) != 10_000 {
		t.Fatalf("got %d hunks, want 10000", len(hs))
	}
	for i, h := range hs {
		if at := 1 + 5*i; h != (Hunk{at, 1, at, 1}) {
			t.Fatalf("hunk %d = %v, want a substitution at %d", i, h, at)
		}
	}
	if !slices.Equal(Apply(a, b, hs), b) {
		t.Fatal("native hunks did not replay")
	}
}

// Each child gets its own lazy loader so the tests can exercise failed
// activation even when another test has already loaded the real library.
func TestComparisonNativeFallback(t *testing.T) {
	const child = "LIDELLE_DIFF_FALLBACK_TEST"
	if os.Getenv(child) == "1" {
		a, b := make([]string, 4_100), make([]string, 4_100)
		for i := range a {
			a[i], b[i] = "before", "after"
		}
		if got, want := CompareHunks(a, b), Hunks(a, b); !slices.Equal(got, want) {
			t.Fatalf("fallback hunks = %v, want %v", got, want)
		}
		if _, ok := lidellediff.Myers(nil, nil); ok {
			t.Fatal("accepted an unavailable or incompatible library")
		}
		return
	}
	for _, mode := range []string{"missing", "wrong ABI", "native error"} {
		t.Run(mode, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "liblidelle-diff.dylib")
			if mode != "missing" {
				if err := exec.Command("xcode-select", "-p").Run(); err != nil {
					t.Skip("Apple command line tools unavailable to build test dylib")
				}
				version, status := "2", "0"
				if mode == "native error" {
					version, status = "1", "-3"
				}
				cmd := exec.Command("clang", "-dynamiclib", "-x", "c", "-o", path, "-")
				cmd.Stdin = strings.NewReader(`#include <stddef.h>
#include <stdint.h>
uint32_t ld_diff_abi_version(void) { return ` + version + `; }
int32_t ld_diff_myers(const uint8_t *a, size_t an, const uint32_t *ao, size_t aon,
                      const uint8_t *b, size_t bn, const uint32_t *bo, size_t bon,
                      uint8_t *out, size_t cap) { return ` + status + `; }
`)
				if out, err := cmd.CombinedOutput(); err != nil {
					t.Fatalf("build test dylib: %v\n%s", err, out)
				}
			}
			cmd := exec.Command(os.Args[0], "-test.run=^TestComparisonNativeFallback$")
			cmd.Env = append(os.Environ(), child+"=1", "MYGO_NATIVE_LIDELLE_DIFF="+path)
			if out, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("fallback process: %v\n%s", err, out)
			}
		})
	}
}
