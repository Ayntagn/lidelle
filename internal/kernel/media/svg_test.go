package media

import (
	"slices"
	"testing"

	"lidelle/internal/kernel/syntax/model"
)

func TestInspectSVGGeometryAndRisks(t *testing.T) {
	const prefix = `<svg xmlns="http://www.w3.org/2000/svg" width="45px" height="32" viewBox="-2 3 90 64">`
	safe := InspectSVG([]byte(prefix + `<rect width="80" height="60"/></svg>`))
	if !safe.Safe || safe.Mode != Native || safe.Width == nil || *safe.Width != (SVGLength{45, "px"}) ||
		safe.Height == nil || safe.Height.Value != 32 || safe.ViewBox == nil || *safe.ViewBox != (SVGViewBox{-2, 3, 90, 64}) {
		t.Fatalf("native geometry: %+v", safe)
	}
	for _, tc := range []struct {
		name, data, code string
		mode             SVGMode
	}{
		{"filter", prefix + `<filter id="blur"/></svg>`, "svg.complex", WebViewImage},
		{"embedded image", prefix + `<image href="data:image/png;base64,YQ=="/></svg>`, "svg.complex", WebViewImage},
		{"external image", prefix + `<image href="https://example.test/sample.png"/></svg>`, "svg.external", Blocked},
		{"script", prefix + `<script/></svg>`, "svg.script", Blocked},
		{"directive", `<!DOCTYPE svg>` + prefix + `</svg>`, "svg.directive", Blocked},
		{"limit", string(make([]byte, MaxSVGBytes+1)), "svg.size", Blocked},
	} {
		t.Run(tc.name, func(t *testing.T) {
			got := InspectSVG([]byte(tc.data))
			issues := got.Diagnostics
			if tc.mode == WebViewImage {
				issues = got.Warnings
			}
			if got.Mode != tc.mode || got.Safe != (tc.mode != Blocked) || !slices.ContainsFunc(issues, func(d model.Diagnostic) bool { return d.Code == tc.code }) {
				t.Fatalf("inspection: %+v", got)
			}
		})
	}
}
