package lsptest

import (
	"encoding/json"
	"strings"
	"unicode/utf16"
)

func fakeQuickFixes(uri, text string, version int) []any {
	edit := quickFixWorkspaceEdit(uri, text, version, "good")
	if edit == nil {
		return nil
	}
	preferred := map[string]any{"title": "Make it good", "kind": "quickfix.direct", "isPreferred": true, "edit": edit}
	disabled := map[string]any{"title": "Disabled fix", "kind": "quickfix", "disabled": map[string]string{"reason": "Needs a declaration"}}
	deferred := map[string]any{"title": "Resolve it", "kind": "quickfix", "data": map[string]any{"uri": uri, "version": version, "key": "unchanged"}}
	command := map[string]any{"title": "Send a command", "command": "fake.fix"}
	combined := map[string]any{"title": "Edit and command", "kind": "quickfix", "edit": edit, "command": command}
	foreign := map[string]any{"title": "Fix another file", "kind": "quickfix", "edit": quickFixWorkspaceEdit(uri+".other", text, version, "other")}
	resource := map[string]any{"title": "Create a file", "kind": "quickfix", "edit": map[string]any{
		"documentChanges": []any{map[string]any{"kind": "create", "uri": uri + ".other"}},
	}}
	old := map[string]any{"title": "Fix an old version", "kind": "quickfix", "edit": quickFixWorkspaceEdit(uri, text, version-1, "old")}
	invalid := map[string]any{"title": "Invalid range", "kind": "quickfix", "edit": map[string]any{
		"changes": map[string]any{uri: []any{quickFixTextEdit(0, 0, 10000, "invalid")}},
	}}
	overlap := map[string]any{"title": "Overlapping ranges", "kind": "quickfix", "edit": map[string]any{
		"changes": map[string]any{uri: []any{quickFixTextEdit(0, 0, 2, "first"), quickFixTextEdit(0, 1, 3, "second")}},
	}}
	return []any{preferred, disabled, deferred, command, combined, foreign, resource, old, invalid, overlap}
}

func quickFixWorkspaceEdit(uri, text string, version int, replacement string) map[string]any {
	var edits []any
	for line, part := range strings.Split(text, "\n") {
		if at := strings.Index(part, "bad"); at >= 0 {
			units := len(utf16.Encode([]rune(part[:at])))
			edits = append(edits, quickFixTextEdit(line, units, units+3, replacement))
		}
	}
	if len(edits) == 0 {
		return nil
	}
	return map[string]any{"documentChanges": []any{map[string]any{
		"textDocument": map[string]any{"uri": uri, "version": version}, "edits": edits,
	}}}
}

func quickFixTextEdit(line, start, end int, newText string) map[string]any {
	return map[string]any{"range": map[string]any{
		"start": map[string]int{"line": line, "character": start},
		"end":   map[string]int{"line": line, "character": end},
	}, "newText": newText}
}

func resolveFakeQuickFix(raw json.RawMessage, texts map[string]string, mode string) map[string]any {
	var action map[string]any
	_ = json.Unmarshal(raw, &action)
	var p struct {
		Data struct {
			URI     string `json:"uri"`
			Version int    `json:"version"`
			Key     string `json:"key"`
		}
	}
	_ = json.Unmarshal(raw, &p)
	if p.Data.Key != "unchanged" {
		return action
	}
	uri := p.Data.URI
	target := uri
	if mode == "foreignResolve" {
		target += ".different"
	}
	action["edit"] = quickFixWorkspaceEdit(target, texts[uri], p.Data.Version, "resolved")
	return action
}
