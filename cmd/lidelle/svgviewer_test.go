package main

import (
	"os"
	"strings"
	"testing"

	"lidelle/internal/kernel/media"
	"lidelle/locales"
)

func TestSVGViewerSafetyAndSource(t *testing.T) {
	for _, tc := range []struct {
		name, xml, warning string
	}{
		{"external", `<svg viewBox="0 0 40 30"><image href="https://example.test/image.png"/></svg>`, locales.SvgExternalReference()},
		{"script", `<svg viewBox="0 0 40 30"><script/></svg>`, locales.SvgActiveContent()},
		{"filter", `<svg viewBox="0 0 40 30"><filter id="blur"/></svg>`, locales.SvgUnsupportedFeatures()},
		{"size", "<svg>\n" + strings.Repeat("<!-- padding -->\n", media.MaxSVGBytes/17+1) + "</svg>", locales.SvgSizeLimit()},
	} {
		t.Run(tc.name, func(t *testing.T) {
			hs := newHarness(t, false)
			a, tt := hs.a, hs.tt
			path := hs.path(tc.name + ".svg")
			if err := os.WriteFile(path, []byte(tc.xml), 0o600); err != nil {
				t.Fatal(err)
			}
			a.openFile(path, true)
			hs.until("SVG source", func() bool { return a.activeEditor() != nil && !a.activeEditor().unread() })
			a.run("view.togglePreview")
			hs.until("SVG inspection", func() bool { return a.activeViewer() != nil && a.activeViewer().loaded })
			if v := a.activeViewer(); v.src != nil || v.err != tc.warning || !tt.HasText(locales.CannotShowWhy(tc.name+".svg", tc.warning)) {
				t.Fatalf("SVG preview: bitmap %v, error %q, UI %q", v.src != nil, v.err, tt.Texts())
			}
			a.run("view.togglePreview")
			hs.settle()
			if a.activeEditor() == nil || a.activeViewer() != nil {
				t.Fatal("source is unavailable")
			}
		})
	}
}
