package lsp

import (
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"
)

func TestQuickFixProtocol(t *testing.T) {
	c, ctx := wave2aClient(t, `{"quickFixes":true}`)
	if !c.CodeActionsSupported(QuickFix) || !c.QuickFixResolveSupported() || c.CodeActionsSupported(FixAll) {
		t.Fatal("quick fix capabilities")
	}
	uri := "file:///client/main.fake"
	version, err := c.OpenContext(ctx, uri, "fake", "🙂bad\nbad\n")
	if err != nil {
		t.Fatal(err)
	}
	wave2aSnapshot(t, ctx, c, &struct{}{}) // the fake's versioned diagnostics have arrived
	span := Range{Start: Position{Character: 2}, End: Position{Character: 5}}
	actions, err := c.QuickFixes(ctx, uri, version, span)
	if err != nil || len(actions) != 10 || !actions[0].Preferred || actions[1].Disabled == nil {
		t.Fatalf("quick fixes: %+v, %v", actions, err)
	}
	if edits, err := actions[0].TextEdits(uri, version); err != nil || len(edits) != 2 || edits[0].Range.Start.Character != 2 {
		t.Fatalf("mapped edits: %+v, %v", edits, err)
	}
	for _, tc := range []struct {
		index int
		want  error
	}{{3, ErrQuickFixCommand}, {4, ErrQuickFixCommand}, {5, ErrWorkspaceEditForeign}, {6, ErrWorkspaceEditResource}, {7, ErrWorkspaceEditVersion}} {
		if _, err := actions[tc.index].TextEdits(uri, version); !errors.Is(err, tc.want) {
			t.Errorf("%s: %v, want %v", actions[tc.index].Title, err, tc.want)
		}
	}
	resolved, err := c.ResolveQuickFix(ctx, actions[2])
	if err != nil {
		t.Fatal(err)
	}
	if edits, err := resolved.TextEdits(uri, version); err != nil || len(edits) != 2 || edits[0].NewText != "resolved" {
		t.Fatalf("resolved mapped edits: %+v, %v", edits, err)
	}
	var wire struct {
		ResolvedActions []json.RawMessage
		CodeActions     []struct {
			TextDocument struct{ URI string }
			Range        Range
			Context      struct {
				Only        []string
				Diagnostics []json.RawMessage
				TriggerKind int
			}
		}
	}
	wave2aSnapshot(t, ctx, c, &wire)
	if len(wire.CodeActions) != 1 || len(wire.ResolvedActions) != 1 {
		t.Fatalf("requests: %+v", wire)
	}
	request := wire.CodeActions[0]
	if request.TextDocument.URI != "file:///server/main.fake" || request.Range != span || request.Context.TriggerKind != 1 ||
		!slices.Equal(request.Context.Only, []string{QuickFix}) || len(request.Context.Diagnostics) != 1 ||
		!strings.Contains(string(request.Context.Diagnostics[0]), `"opaque":"kept"`) {
		t.Fatalf("request: %+v", request)
	}
	if !strings.Contains(string(wire.ResolvedActions[0]), `"uri":"file:///server/main.fake"`) {
		t.Fatalf("resolve opaque server data changed: %s", wire.ResolvedActions[0])
	}
	if _, err := c.QuickFixes(ctx, uri, version+1, span); !errors.Is(err, ErrWorkspaceEditVersion) {
		t.Fatalf("outdated request: %v", err)
	}
	// Versionless diagnostics do not replace the proof of which text a fix targets.
	c.publishedDiagnostics(json.RawMessage(`{"uri":"` + uri + `","diagnostics":[{"range":{"start":{"line":0,"character":2},"end":{"line":0,"character":5}}}]}`))
	if _, err := c.QuickFixes(ctx, uri, version, span); err != nil {
		t.Fatal(err)
	}
	wave2aSnapshot(t, ctx, c, &wire)
	if len(wire.CodeActions) != 2 || len(wire.CodeActions[1].Context.Diagnostics) != 0 {
		t.Fatalf("versionless diagnostics sent: %+v", wire.CodeActions)
	}
}

func TestQuickFixTextEditShapeAndOrder(t *testing.T) {
	uri := "file:///a.fake"
	for _, tc := range []struct {
		edits string
		want  string
	}{
		{`[{"newText":"missing range"}]`, ""},
		{`[{"range":{"start":{"line":0},"end":{"line":0,"character":0}},"newText":"missing character"}]`, ""},
		{`[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}}}]`, ""},
		{`[
			{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":0}},"newText":"first"},
			{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"newText":"second"}
		]`, "firstsecond"},
	} {
		a, err := decodeQuickFix(json.RawMessage(`{"title":"test","edit":{"changes":{"` + uri + `":` + tc.edits + `}}}`))
		if err != nil {
			t.Fatal(err)
		}
		edits, err := a.TextEdits(uri, 1)
		if tc.want == "" {
			if !errors.Is(err, ErrQuickFixInvalid) {
				t.Errorf("invalid edit %s: %v", tc.edits, err)
			}
		} else if err != nil || len(edits) != 1 || edits[0].NewText != tc.want || edits[0].Range.End.Character != 1 {
			t.Errorf("merged edits %+v, %v, want %q", edits, err, tc.want)
		}
	}
}
