package macos_test

import (
	"context"
	"errors"
	"image"
	"image/color"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"lidelle/internal/platform/macos"
)

const sample = "testdata/lidelle-sample.pdf"

func openPDF(t *testing.T, path string) macos.PDFSession {
	t.Helper()
	session, err := macos.OpenPDF(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		if err := session.Close(); err != nil {
			t.Error(err)
		}
	})
	return session
}

func TestPDFKitFixture(t *testing.T) {
	ctx := t.Context()
	session := openPDF(t, sample)
	if info, err := session.Info(ctx); err != nil || info.PageCount != 2 || info.Locked {
		t.Fatalf("Info = %+v, %v", info, err)
	}
	hits, err := session.Find(ctx, "Lidelle sample")
	if err != nil || len(hits) != 2 {
		t.Fatalf("Find = %+v, %v", hits, err)
	}
	for i, hit := range hits {
		if len(hit.Pages) != 1 || hit.Pages[0].Page != i || len(hit.Pages[0].Rects) == 0 {
			t.Errorf("hit %d has invalid geometry: %+v", i, hit)
		}
	}
	selection, err := session.Select(ctx, 0, macos.PDFPoint{X: 24, Y: 115}, macos.PDFPoint{X: 134, Y: 115})
	if err != nil || !strings.Contains(selection.Text, "Lidelle") || len(selection.Pages) != 1 {
		t.Errorf("Select = %+v, %v", selection, err)
	}
	first, err := session.Render(ctx, 0, 1)
	if err != nil || first.Bounds() != image.Rect(0, 0, 240, 160) {
		t.Fatalf("Render(0) = %v, %v", first, err)
	}
	if got := color.RGBAModel.Convert(first.At(30, 130)); got != (color.RGBA{R: 255, A: 255}) {
		t.Errorf("rendered red square = %v", got)
	}
	memoized, err := session.Render(ctx, 0, 1)
	if err != nil || memoized != first {
		t.Errorf("second render did not reuse the bitmap: %v", err)
	}
	rotated, err := session.Render(ctx, 1, 1)
	if err != nil || rotated.Bounds() != image.Rect(0, 0, 120, 200) {
		t.Fatalf("rotated crop Render = %v, %v", rotated, err)
	}
	if got := color.RGBAModel.Convert(rotated.At(20, 25)); got != (color.RGBA{B: 255, A: 255}) {
		t.Errorf("rotated blue square = %v", got)
	}
	large, err := session.Render(ctx, 0, 1000)
	if err != nil || large.Bounds().Empty() || large.Bounds().Dx()*large.Bounds().Dy() > 8_388_608 {
		t.Fatalf("capped render = %v, %v", large, err)
	}
	if _, err := session.Render(ctx, 2, 1); !errors.Is(err, macos.ErrPage) {
		t.Errorf("invalid page = %v", err)
	}
	if _, err := session.Render(ctx, 0, 0); !errors.Is(err, macos.ErrScale) {
		t.Errorf("invalid scale = %v", err)
	}
}

func TestPDFKitUnlockAndClose(t *testing.T) {
	ctx := t.Context()
	session := openPDF(t, "testdata/lidelle-protected.pdf")
	if info, err := session.Info(ctx); err != nil || !info.Encrypted || !info.Locked {
		t.Fatalf("locked Info = %+v, %v", info, err)
	}
	if _, err := session.Render(ctx, 0, 1); !errors.Is(err, macos.ErrLocked) {
		t.Errorf("locked Render = %v", err)
	}
	if err := session.Unlock(ctx, "wrong"); !errors.Is(err, macos.ErrPassword) {
		t.Errorf("bad password = %v", err)
	}
	if err := session.Unlock(ctx, "sample"); err != nil {
		t.Fatal(err)
	}
	if info, err := session.Info(ctx); err != nil || info.Locked || info.PageCount != 2 {
		t.Errorf("unlocked Info = %+v, %v", info, err)
	}
	if _, err := session.Render(ctx, 0, 0.5); err != nil {
		t.Errorf("unlocked Render = %v", err)
	}
	if err := session.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := session.Info(ctx); !errors.Is(err, macos.ErrClosed) {
		t.Errorf("closed Info = %v", err)
	}
}

func TestPDFKitBitmapLRU(t *testing.T) {
	session := openPDF(t, sample)
	ctx := t.Context()
	render := func(page int, scale float64) image.Image {
		t.Helper()
		bitmap, err := session.Render(ctx, page, scale)
		if err != nil {
			t.Fatal(err)
		}
		return bitmap
	}
	first, second := render(0, 8), render(1, 10)
	if hot := render(0, 8); hot != first {
		t.Fatal("first bitmap was evicted below budget")
	}
	render(0, 11)
	if hot := render(0, 8); hot != first {
		t.Fatal("least recently used bitmap was retained ahead of the hot bitmap")
	}
	if reloaded := render(1, 10); reloaded == second {
		t.Fatal("cache did not evict the least recently used bitmap above 32 MiB")
	}
	old := render(0, 1)
	for _, scale := range []float64{1.25, 1.5, 1.75, 2} {
		render(0, scale)
	}
	if reloaded := render(0, 1); reloaded == old {
		t.Fatal("cache did not evict its fifth page")
	}
}

func TestPDFKitConcurrentUse(t *testing.T) {
	session := openPDF(t, sample)
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := session.Info(ctx); !errors.Is(err, context.Canceled) {
		t.Errorf("canceled Info = %v", err)
	}
	var workers sync.WaitGroup
	for index := range 8 {
		workers.Go(func() {
			if _, err := session.Render(t.Context(), index%2, 0.75); err != nil && !errors.Is(err, macos.ErrClosed) {
				t.Error(err)
			}
		})
	}
	if err := session.Close(); err != nil {
		t.Error(err)
	}
	workers.Wait()
}

func TestPDFKitStPetersburg(t *testing.T) {
	path := filepath.Join("..", "..", "..", "..", "output", "pdf", "st-petersburg.pdf")
	if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
		t.Skip("read-only st-petersburg.pdf sample is absent")
	} else if err != nil {
		t.Fatal(err)
	}
	ctx := t.Context()
	session := openPDF(t, path)
	info, err := session.Info(ctx)
	if err != nil || info.PageCount != 7 {
		t.Fatalf("Info = %+v, %v", info, err)
	}
	hits, err := session.Find(ctx, "圣彼得堡")
	if err != nil || len(hits) != 17 {
		t.Fatalf("Find returned %d hits, %v", len(hits), err)
	}
	first, err := session.Render(ctx, 0, 1)
	if err != nil || first == nil || first.Bounds().Empty() {
		t.Fatalf("first page failed to render: %v", err)
	}
	rect := first.Bounds()
	ink := false
	for y := rect.Min.Y; y < rect.Max.Y && !ink; y++ {
		for x := rect.Min.X; x < rect.Max.X; x++ {
			r, g, b, _ := first.At(x, y).RGBA()
			if min(r, g, b) < 0xf000 {
				ink = true
				break
			}
		}
	}
	if !ink {
		t.Fatal("first page is blank")
	}
	t.Logf("pages=%d, Find(%q)=%d, first page=%dx%d", info.PageCount, "圣彼得堡", len(hits), rect.Dx(), rect.Dy())
}
