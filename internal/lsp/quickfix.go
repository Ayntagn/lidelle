package lsp

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
)

const (
	QuickFix           = "quickfix"
	maxQuickFixReply   = 4 << 20
	maxQuickFixActions = 200
	maxQuickFixEdits   = 256
	maxQuickFixText    = 1 << 20
)

var (
	ErrQuickFixCommand = errors.New("this action requires command execution")
	ErrQuickFixNoEdit  = errors.New("this action has no text edit")
	ErrQuickFixInvalid = errors.New("this action has invalid text edits")
)

type QuickFixAction struct {
	CodeAction
	Preferred bool `json:"isPreferred"`
	wire      json.RawMessage
}

// QuickFixResolveSupported reports whether actions may obtain their edits lazily.
func (c *Client) QuickFixResolveSupported() bool { return c.caps.CodeActionResolve }

// DocumentAtVersion reports whether version is still the server's latest
// synchronized view of uri.
func (c *Client) DocumentAtVersion(uri string, version int) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	doc := c.documents[uri]
	return doc != nil && doc.synced && doc.version == version
}

// QuickFixes requests actions for span, including only intersecting diagnostics
// published for version. Diagnostics remain opaque to preserve server data.
func (c *Client) QuickFixes(ctx context.Context, uri string, version int, span Range) ([]QuickFixAction, error) {
	c.mu.Lock()
	doc := c.documents[uri]
	if doc == nil || !doc.synced || doc.version != version {
		c.mu.Unlock()
		return nil, ErrWorkspaceEditVersion
	}
	var published []json.RawMessage
	if doc.versionedDiagnostics {
		published = doc.diagnostics
	}
	c.mu.Unlock()

	diagnostics := []json.RawMessage{}
	for _, raw := range published {
		var d struct {
			Range *Range `json:"range"`
		}
		if json.Unmarshal(raw, &d) == nil && d.Range != nil && rangesIntersect(span, *d.Range) {
			diagnostics = append(diagnostics, raw)
		}
	}
	res, err := c.Call(ctx, "textDocument/codeAction", map[string]any{
		"textDocument": map[string]any{"uri": uri},
		"range":        span,
		"context":      map[string]any{"only": []string{QuickFix}, "diagnostics": diagnostics, "triggerKind": 1},
	})
	if err != nil {
		return nil, err
	}
	if len(res) > maxQuickFixReply {
		return nil, ErrQuickFixInvalid
	}
	var items []json.RawMessage
	if err := json.Unmarshal(res, &items); err != nil {
		return nil, err
	}
	var actions []QuickFixAction
	for _, raw := range items {
		a, err := decodeQuickFix(raw)
		if err != nil {
			return nil, err
		}
		if a.Title != "" && quickFixKind(a.Kind) {
			actions = append(actions, a)
			if len(actions) == maxQuickFixActions {
				break
			}
		}
	}
	return actions, nil
}

func quickFixKind(kind string) bool {
	return kind == "" || kind == QuickFix || strings.HasPrefix(kind, QuickFix+".")
}

func decodeQuickFix(raw json.RawMessage) (QuickFixAction, error) {
	a := QuickFixAction{wire: raw}
	err := json.Unmarshal(raw, &a)
	return a, err
}

// ResolveQuickFix sends the original action including its opaque data.
func (c *Client) ResolveQuickFix(ctx context.Context, a QuickFixAction) (QuickFixAction, error) {
	res, err := c.Call(ctx, "codeAction/resolve", a.wire)
	if err != nil {
		return QuickFixAction{}, err
	}
	if len(res) > maxQuickFixReply {
		return QuickFixAction{}, ErrQuickFixInvalid
	}
	resolved, err := decodeQuickFix(res)
	if err == nil && (resolved.Title != a.Title || !quickFixKind(resolved.Kind)) {
		err = ErrQuickFixInvalid
	}
	return resolved, err
}

func comparePosition(a, b Position) int {
	if c := cmp.Compare(a.Line, b.Line); c != 0 {
		return c
	}
	return cmp.Compare(a.Character, b.Character)
}

func rangesIntersect(a, b Range) bool {
	if comparePosition(b.Start, b.End) > 0 || b.Start.Line < 0 || b.Start.Character < 0 || b.End.Character < 0 {
		return false
	}
	if a.Start == b.Start {
		return true
	}
	return comparePosition(a.Start, b.End) < 0 && comparePosition(b.Start, a.End) < 0
}

// TextEdits accepts only a single-document, command-free, unannotated edit.
// Same-position insertions are merged in protocol order before applying them.
func (a QuickFixAction) TextEdits(uri string, version int) ([]TextEdit, error) {
	if len(a.Command) > 0 && string(a.Command) != "null" {
		return nil, ErrQuickFixCommand
	}
	if a.Edit == nil {
		return nil, ErrQuickFixNoEdit
	}
	for _, change := range a.Edit.DocumentChanges {
		if change.Kind != "" {
			return nil, ErrWorkspaceEditResource
		}
	}
	edits, err := a.Edit.editsFor(uri, version)
	if err != nil {
		return nil, err
	}
	if len(edits) == 0 {
		return nil, ErrQuickFixNoEdit
	}
	if len(edits) > maxQuickFixEdits || !completeQuickFixEdits(a.wire) {
		return nil, ErrQuickFixInvalid
	}
	bytes := 0
	for _, edit := range edits {
		if edit.AnnotationID != "" {
			return nil, ErrWorkspaceEditUnsupported
		}
		bytes += len(edit.NewText)
		if bytes > maxQuickFixText || comparePosition(edit.Range.Start, edit.Range.End) > 0 {
			return nil, ErrQuickFixInvalid
		}
	}
	slices.SortStableFunc(edits, func(a, b TextEdit) int { return comparePosition(a.Range.Start, b.Range.Start) })
	out := edits[:0]
	for i := 0; i < len(edits); {
		edit := edits[i]
		i++
		if i < len(edits) && edit.Range.Start == edits[i].Range.Start {
			var joined strings.Builder
			joined.WriteString(edit.NewText)
			for i < len(edits) && edit.Range.Start == edits[i].Range.Start {
				if edit.Range.End != edit.Range.Start {
					return nil, ErrQuickFixInvalid
				}
				edit.Range.End = edits[i].Range.End
				joined.WriteString(edits[i].NewText)
				i++
			}
			edit.NewText = joined.String()
		}
		out = append(out, edit)
	}
	return out, nil
}

// Only explicit positions and replacement text are valid. An omitted field
// would otherwise look like a zero offset or a deletion after JSON decoding.
func completeQuickFixEdits(raw json.RawMessage) bool {
	type coordinate struct{ Line, Character *int }
	type edit struct {
		Range   *struct{ Start, End *coordinate }
		NewText *string
	}
	var a struct {
		Edit struct {
			Changes         map[string][]edit
			DocumentChanges []struct{ Edits []edit }
		}
	}
	if json.Unmarshal(raw, &a) != nil {
		return false
	}
	valid := func(edits []edit) bool {
		for _, e := range edits {
			if e.NewText == nil || e.Range == nil || e.Range.Start == nil || e.Range.End == nil ||
				e.Range.Start.Line == nil || e.Range.Start.Character == nil || e.Range.End.Line == nil || e.Range.End.Character == nil {
				return false
			}
		}
		return true
	}
	for _, edits := range a.Edit.Changes {
		if !valid(edits) {
			return false
		}
	}
	for _, d := range a.Edit.DocumentChanges {
		if !valid(d.Edits) {
			return false
		}
	}
	return true
}
