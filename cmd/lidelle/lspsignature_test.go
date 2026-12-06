package main

import (
	"encoding/json"
	"os"
	"testing"

	"github.com/egoist/mygo/ui"

	"lidelle/internal/lsp"
)

func withWave2AServer(t *testing.T, options map[string]any) *harness {
	t.Helper()
	t.Setenv("LIDELLE_FAKE_LSP", "1")
	manifest, err := json.Marshal(map[string]any{
		"name": "fake",
		"contributes": map[string]any{
			"languages": []any{map[string]any{"id": "fake", "extensions": []string{".fake"}}},
			"languageServers": []any{map[string]any{"id": "fake.server", "languages": []string{"fake"},
				"command": os.Args[0], "args": []string{"-test.run=^$"}, "initializationOptions": options}},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	hs := newHarness(t, false)
	withPlugins(hs, map[string]map[string]string{"fake": {"plugin.json": string(manifest)}})
	t.Cleanup(stopServers)
	t.Cleanup(hs.a.closeWave2ALSP)
	return hs
}

func signatureRequests(hs *harness) []lsp.SignatureHelpContext {
	hs.t.Helper()
	var wire struct {
		SignatureRequests []struct{ Context lsp.SignatureHelpContext }
	}
	if err := json.Unmarshal(fakeCall(hs, "test/snapshot"), &wire); err != nil {
		hs.t.Fatal(err)
	}
	var contexts []lsp.SignatureHelpContext
	for _, request := range wire.SignatureRequests {
		contexts = append(contexts, request.Context)
	}
	return contexts
}

func TestSignatureHelpTypingAndDismissal(t *testing.T) {
	hs := withWave2AServer(t, map[string]any{"signatureHelp": true})
	a, tt := hs.a, hs.tt
	d := openHover(hs, "call.fake", "call")
	hs.place(d, 4, 4)
	tt.Type("(")
	shown := func() bool { s := signatureHelps[a]; return s != nil && s.help != nil }
	hs.until("signature help", shown)
	s := signatureHelps[a]
	if s.label[s.start:s.end] != "🙂" {
		t.Fatalf("wrong overload or parameter: %+v", s)
	}
	tt.Type("x")
	hs.settle()
	if !shown() || len(signatureRequests(hs)) != 1 {
		t.Fatal("ordinary argument typing did not preserve the signature without a request")
	}
	tt.Type(",")
	hs.settle()
	requests := signatureRequests(hs)
	if len(requests) != 2 || requests[0].TriggerCharacter != "(" || requests[0].IsRetrigger ||
		requests[1].TriggerCharacter != "," || !requests[1].IsRetrigger || requests[1].ActiveHelp == nil {
		t.Fatalf("trigger/retrigger: %+v", requests)
	}
	tt.Type(")")
	hs.settle()
	if signatureHelps[a] != nil {
		t.Fatal("closing the call retained signature help")
	}

	hs.key(ui.Ctrl|ui.Shift, ui.KeySpace)
	hs.until("manual signature help", shown)
	requests = signatureRequests(hs)
	if len(requests) != 3 || requests[2].TriggerKind != lsp.SignatureInvoked {
		t.Fatalf("manual request: %+v", requests)
	}
	a.complete()
	hs.until("completion list", func() bool { return len(a.completion.items) > 0 })
	hs.key(0, ui.KeyEscape)
	if a.completion.ed != nil || signatureHelps[a] != nil {
		t.Fatal("Escape left the completion or signature state active")
	}
	a.run(cmdSignatureHelp)
	hs.until("signature command", shown)
	hs.place(d, 1, 3)
	if signatureHelps[a] != nil {
		t.Fatal("selection change retained signature state")
	}
	hs.place(d, 2, 2)
	a.run(cmdSignatureHelp)
	hs.until("signature restored", shown)
	tt.SetFocused(false)
	hs.settle()
	if signatureHelps[a] != nil {
		t.Fatal("blur retained signature state")
	}
}

func TestSignatureHelpIMEAndPlainText(t *testing.T) {
	hs := withWave2AServer(t, map[string]any{"signatureHelp": true})
	d := openHover(hs, "ime.fake", "call")
	hs.place(d, 4, 4)
	hs.tt.Compose("(", 1)
	hs.settle()
	if !d.composing || len(signatureRequests(hs)) != 0 || signatureHelps[hs.a] != nil {
		t.Fatal("marked IME text sent a signature request")
	}
	hs.tt.Type("(")
	hs.until("committed IME trigger", func() bool { s := signatureHelps[hs.a]; return s != nil && s.help != nil })
	for _, name := range []string{"notes.txt", "events.log", "offline.go"} {
		path := hs.path(name)
		if err := os.WriteFile(path, []byte("call"), 0o644); err != nil {
			t.Fatal(err)
		}
		hs.a.openFile(path, true)
		hs.settle()
		hs.place(hs.a.activeEditor(), 4, 4)
		hs.tt.Type("(")
		hs.settle()
		if signatureHelps != nil || len(signatureRequests(hs)) != 1 {
			t.Fatalf("%s caused a signature request or retained state", name)
		}
	}
}

func TestSignatureHelpCanceledCompositionDoesNotTrigger(t *testing.T) {
	hs := withWave2AServer(t, map[string]any{"signatureHelp": true})
	d := openHover(hs, "ime.fake", "call(")
	hs.place(d, 5, 5)
	hs.tt.Compose("かな", 2)
	hs.settle()
	if !d.composing {
		t.Fatal("marked text was not active")
	}
	hs.tt.Compose("", 0)
	hs.settle()
	if d.composing || d.buf.String() != "call(" || len(signatureRequests(hs)) != 0 || signatureHelps[hs.a] != nil {
		t.Fatal("cancelled composition retriggered the existing opening parenthesis")
	}
}

func TestSignatureHelpLateResponseAndServerExit(t *testing.T) {
	hs := withWave2AServer(t, map[string]any{"signatureHelp": true, "signatureMode": "late"})
	a := hs.a
	d := openHover(hs, "call.fake", "call")
	hs.place(d, 2, 2)
	a.showSignatureHelp(d)
	holdLate(hs)
	hs.place(d, 3, 3)
	releaseLate(hs)
	if signatureHelps[a] != nil {
		t.Fatal("old signature appeared at a different caret")
	}
	a.run(cmdSignatureHelp)
	hs.until("signature shown at current caret", func() bool { s := signatureHelps[a]; return s != nil && s.help != nil })
	s := a.lspRunningFor(d.document)
	s.stop()
	hs.until("signature released on server stop", func() bool { return signatureHelps[a] == nil })
	lspServers.Lock()
	defer lspServers.Unlock()
	if s.wave2a != nil {
		t.Fatal("the stopped server retained an active signature client")
	}
}
