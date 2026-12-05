package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/platform/macos"
	"lidelle/locales"
)

func openPDFTab(t *testing.T, hs *harness, path string) (*colTab, *pdfViewer) {
	t.Helper()
	path, err := filepath.Abs(path)
	if err != nil {
		t.Fatal(err)
	}
	hs.a.openFile(path, true)
	tab := hs.a.activeTab()
	if tab == nil || tab.view == nil || tab.view.pdf == nil {
		t.Fatal("the PDF did not open a native viewer tab")
	}
	p := tab.view.pdf
	hs.until("PDFKit session", func() bool { return p.session != nil || p.openErr != nil })
	if p.openErr != nil {
		t.Fatal(p.openErr)
	}
	return tab, p
}

func clickPDFControl(t *testing.T, tt *ui.Tester, label string) {
	t.Helper()
	if err := tt.Click(label); err != nil {
		t.Fatal(err)
	}
}

func TestPDFViewerNavigationSearchAndRelease(t *testing.T) {
	path := filepath.Join("..", "..", "..", "output", "pdf", "st-petersburg.pdf")
	if _, err := os.Stat(path); errors.Is(err, os.ErrNotExist) {
		t.Skip("read-only st-petersburg.pdf sample is absent")
	} else if err != nil {
		t.Fatal(err)
	}
	hs := newHarness(t, false)
	a, tt := hs.a, hs.tt
	tt.SetSize(640, 444)
	tab, p := openPDFTab(t, hs, path)
	hs.until("first PDF page", func() bool { return p.frame.picture != nil })
	if p.info.PageCount != 7 || p.page != 0 || !tt.HasText("1 / 7") || !tt.HasText(p.status()) {
		t.Fatalf("first page and status missing: %+v, %q", p.info, tt.Texts())
	}
	clickPDFControl(t, tt, locales.PdfNextPage())
	hs.until("second PDF page", func() bool { return p.frame.picture != nil && p.frame.page == 1 })
	if !tt.HasText("2 / 7") {
		t.Errorf("second page label missing: %q", tt.Texts())
	}
	clickPDFControl(t, tt, locales.PdfPreviousPage())
	hs.until("first PDF page again", func() bool { return p.frame.picture != nil && p.frame.page == 0 })
	before := tt.Image()

	a.run("edit.find")
	hs.settle()
	if !tt.Focused(locales.PdfFind()) {
		t.Fatal("Find did not focus the PDF search field")
	}
	tt.Type("圣彼得堡")
	hs.until("PDF search results", func() bool { return len(p.results.pages) == 17 })
	if p.hit != 0 || len(p.results.marks[p.page]) == 0 || !tt.HasText(locales.FindCount(1, 17)) {
		t.Fatalf("current hit and page overlays missing: page %d, hit %d, %q", p.page, p.hit, tt.Texts())
	}
	if p.page != 0 {
		t.Fatalf("the first hit moved to page %d, want the title page", p.page+1)
	}
	canvas, ok := findIn(t, tt, locales.PdfLabel(tab.view.name()), ui.Rect{Y: 200, W: 640, H: 244})
	if !ok {
		t.Fatal("PDF canvas is absent")
	}
	box := pdfMarkRect(p.frame.shape, p.results.marks[p.page][0].box, p.paper(canvas))
	x, y := int(box.X+box.W/2), int(box.Y+box.H/2)
	if before.RGBAAt(x, y) == tt.Image().RGBAAt(x, y) {
		t.Fatalf("the search did not paint the hit at %d, %d", x, y)
	}
	hs.shot("m2-pdf-search")
	clickPDFControl(t, tt, locales.FindPrevMatch(keyText("Shift+Enter")))
	hs.until("last PDF hit", func() bool { return p.hit == 16 && p.frame.picture != nil && p.frame.page == p.page })
	clickPDFControl(t, tt, locales.FindNextMatch())
	hs.until("wrapped PDF hit", func() bool { return p.hit == 0 && p.frame.picture != nil && p.frame.page == p.page })
	clickPDFControl(t, tt, locales.PdfZoomIn())
	hs.until("zoomed PDF", func() bool { return p.zoom > 0 && p.render == nil })
	clickPDFControl(t, tt, locales.PdfFit())
	hs.until("fitted PDF", func() bool { return p.zoom == 0 && p.render == nil })
	clickPDFControl(t, tt, locales.PdfNextPage())
	hs.until("PDF page to suspend", func() bool { return p.frame.picture != nil && p.frame.page == p.page })
	clickPDFControl(t, tt, locales.PdfZoomIn())
	hs.until("PDF zoom to suspend", func() bool { return p.zoom > 0 && p.render == nil })

	session, page, zoom := p.session, p.page, p.zoom
	a.newFile()
	if p.session != nil || p.frame.picture != nil || p.prefetch != nil || p.results.marks != nil {
		t.Fatal("tab switch retained PDF resources")
	}
	hs.until("PDF session closure", func() bool {
		_, err := session.Info(t.Context())
		return errors.Is(err, macos.ErrClosed)
	})

	a.openFile(tab.path(), true)
	hs.until("reopened PDF session and page", func() bool { return p.session != nil && p.frame.picture != nil })
	if p.session == session || p.page != page || p.zoom != zoom {
		t.Fatalf("restored PDF session/page/zoom = %p/%d/%g", p.session, p.page, p.zoom)
	}
	session = p.session
	a.closeTab(tab, nil, nil)
	if p.session != nil || p.frame.picture != nil {
		t.Fatal("closing the tab retained PDF resources")
	}
	hs.until("closed PDF session", func() bool {
		_, err := session.Info(t.Context())
		return errors.Is(err, macos.ErrClosed)
	})
}

func TestPDFViewerUnlock(t *testing.T) {
	hs := newHarness(t, true)
	tt := hs.tt
	path := filepath.Join("..", "..", "internal", "platform", "macos", "testdata", "lidelle-protected.pdf")
	_, p := openPDFTab(t, hs, path)
	if !p.info.Locked || !tt.HasText(locales.PdfLocked()) {
		t.Fatalf("unlock form is missing: %q", tt.Texts())
	}
	clickPDFControl(t, tt, locales.PdfPassword())
	tt.Type("wrong")
	tt.Key(0, ui.KeyEnter)
	hs.until("incorrect PDF password", func() bool { return tt.HasText(locales.PdfWrongPassword()) })
	if p.password != "" || !p.info.Locked {
		t.Fatal("the viewer kept the failed password")
	}
	clickPDFControl(t, tt, locales.PdfPassword())
	tt.Type("sample")
	if tt.HasText("sample") {
		t.Fatal("the password field displays the PDF password")
	}
	clickPDFControl(t, tt, locales.PdfUnlock())
	hs.until("unlocked PDF page", func() bool { return p.frame.picture != nil })
	if p.password != "" || p.info.Locked || p.info.PageCount != 2 {
		t.Fatalf("unlock state: %+v", p.info)
	}
	hs.a.newFile()
	hs.settle()
	hs.a.openFile(p.path, true)
	hs.until("relocked PDF", func() bool { return p.info.Locked })
	if p.password != "" || p.frame.picture != nil {
		t.Fatal("the hidden encrypted PDF retained decrypted resources")
	}
}
