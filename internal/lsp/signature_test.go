package lsp

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"slices"
	"testing"
	"time"
)

func wave2aClient(t *testing.T, init string) (*Client, context.Context) {
	t.Helper()
	cmd := exec.Command(os.Args[0])
	cmd.Env = append(os.Environ(), "LIDELLE_FAKE_LSP=1")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	t.Cleanup(cancel)
	c, err := Start(ctx, Options{Cmd: cmd, RootURI: "file:///client", InitOptions: json.RawMessage(init),
		PathMappings: []PathMapping{{"file:///client", "file:///server"}},
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(c.Close)
	return c, ctx
}

func wave2aSnapshot(t *testing.T, ctx context.Context, c *Client, out any) {
	t.Helper()
	res, err := c.Call(ctx, "test/snapshot", nil)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(res, out); err != nil {
		t.Fatal(err)
	}
}

func TestSignatureHelpProtocol(t *testing.T) {
	c, ctx := wave2aClient(t, `{"signatureHelp":true}`)
	if !c.SignatureHelpSupported() || !c.SignatureTrigger("(", false) || c.SignatureTrigger(",", false) ||
		!c.SignatureTrigger(",", true) || !c.SignatureTrigger("(", true) || c.SignatureTrigger("x", true) {
		t.Fatal("signature help trigger capabilities")
	}
	uri := "file:///client/main.fake"
	if _, err := c.OpenContext(ctx, uri, "fake", "😀调用("); err != nil {
		t.Fatal(err)
	}
	pos := Position{Character: 5}
	first := SignatureHelpContext{TriggerKind: SignatureCharacter, TriggerCharacter: "("}
	helps, err := c.SignatureHelpAt(ctx, uri, pos, first)
	if err != nil || helps.ActiveSignature != 1 {
		t.Fatalf("signature help = %+v, %v", helps, err)
	}
	label, start, end := helps.ActiveLabel()
	if label != "call(中文, 🙂)" || label[start:end] != "🙂" {
		t.Fatalf("highlight %q[%d:%d]", label, start, end)
	}
	_, err = c.SignatureHelpAt(ctx, uri, pos, SignatureHelpContext{TriggerKind: SignatureCharacter,
		TriggerCharacter: ",", IsRetrigger: true, ActiveHelp: &helps})
	if err != nil {
		t.Fatal(err)
	}
	var wire struct {
		Events            []string
		SignatureRequests []struct {
			TextDocument struct{ URI string }
			Position     Position
			Context      SignatureHelpContext
		}
		Initialize struct {
			Capabilities struct {
				TextDocument struct{ SignatureHelp json.RawMessage }
			}
		}
	}
	wave2aSnapshot(t, ctx, c, &wire)
	if !slices.Equal(wire.Events, []string{"textDocument/didOpen", "textDocument/signatureHelp", "textDocument/signatureHelp"}) {
		t.Fatalf("request order: %v", wire.Events)
	}
	caps := string(wire.Initialize.Capabilities.TextDocument.SignatureHelp)
	if caps == "" || normalizedJSON(t, json.RawMessage(caps)) != normalizedJSON(t, json.RawMessage(`{"contextSupport":true,
		"signatureInformation":{"activeParameterSupport":true,"parameterInformation":{"labelOffsetSupport":true}}}`)) {
		t.Fatalf("client capabilities: %s", caps)
	}
	if len(wire.SignatureRequests) != 2 {
		t.Fatalf("signature requests: %+v", wire.SignatureRequests)
	}
	a, b := wire.SignatureRequests[0], wire.SignatureRequests[1]
	if a.TextDocument.URI != "file:///server/main.fake" || a.Position != pos || a.Context != first ||
		!b.Context.IsRetrigger || b.Context.TriggerCharacter != "," || b.Context.ActiveHelp == nil || b.Context.ActiveHelp.ActiveSignature != 1 {
		t.Fatalf("signature requests: %+v", wire.SignatureRequests)
	}
}

func TestSignatureHelpParameterLabels(t *testing.T) {
	for _, c := range []struct{ label, parameters, active, want string }{
		{"f(x, x)", `[{"label":"x"},{"label":"x"}]`, "1", "x"},
		{"f(中文, 🙂)", `[{"label":"中文"},{"label":[6,8]}]`, "0", "中文"},
		{"f(🙂)", `[{"label":[3,4]}]`, "0", ""}, // inside the surrogate pair
		{"f(🙂)", `[{"label":[2,100]}]`, "0", ""},
		{"f(🙂)", `[{"label":[2,4,5]}]`, "0", ""},
		{"f(🙂)", `[{"label":[2,4]}]`, "3", ""},
	} {
		var help SignatureHelp
		payload := `{"signatures":[{"label":"` + c.label + `","parameters":` + c.parameters + `}],"activeParameter":` + c.active + `}`
		if err := json.Unmarshal([]byte(payload), &help); err != nil {
			t.Fatal(err)
		}
		label, s, e := help.ActiveLabel()
		if label != c.label || label[s:e] != c.want || c.label == "f(x, x)" && s != 5 {
			t.Errorf("%s = %q[%d:%d], want %q", payload, label, s, e, c.want)
		}
	}
}
