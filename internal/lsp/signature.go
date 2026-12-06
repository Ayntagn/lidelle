package lsp

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"unicode/utf16"
)

const (
	SignatureInvoked   = 1
	SignatureCharacter = 2
	maxSignatureReply  = 128 << 10
)

type signatureTriggers struct {
	Trigger   []string `json:"triggerCharacters"`
	Retrigger []string `json:"retriggerCharacters"`
}

// SignatureHelpSupported reports whether the server offers signature help.
func (c *Client) SignatureHelpSupported() bool { return c.caps.Signature }

// SignatureTrigger reports whether char triggers help in the current session.
func (c *Client) SignatureTrigger(char string, showing bool) bool {
	triggers := c.caps.SignatureTriggers
	return c.caps.Signature && char != "" &&
		(slices.Contains(triggers.Trigger, char) || showing && slices.Contains(triggers.Retrigger, char))
}

type SignatureHelpContext struct {
	TriggerKind      int            `json:"triggerKind"`
	TriggerCharacter string         `json:"triggerCharacter,omitempty"`
	IsRetrigger      bool           `json:"isRetrigger"`
	ActiveHelp       *SignatureHelp `json:"activeSignatureHelp,omitempty"`
}

type SignatureHelp struct {
	Signatures      []SignatureInformation `json:"signatures"`
	ActiveSignature int                    `json:"activeSignature,omitempty"`
	ActiveParameter int                    `json:"activeParameter,omitempty"`
}

type SignatureInformation struct {
	Label           string                 `json:"label"`
	Parameters      []ParameterInformation `json:"parameters,omitempty"`
	ActiveParameter *int                   `json:"activeParameter,omitempty"`
}

type ParameterInformation struct {
	Label json.RawMessage `json:"label"`
}

// SignatureHelpAt requests signatures for a position in a synchronized document.
func (c *Client) SignatureHelpAt(ctx context.Context, uri string, pos Position, trigger SignatureHelpContext) (SignatureHelp, error) {
	params := docPos(uri, pos)
	params["context"] = trigger
	res, err := c.Call(ctx, "textDocument/signatureHelp", params)
	if err != nil {
		return SignatureHelp{}, err
	}
	if len(res) > maxSignatureReply {
		return SignatureHelp{}, errors.New("signature help exceeds the display limit")
	}
	var help SignatureHelp
	err = json.Unmarshal(res, &help)
	if help.ActiveSignature < 0 || help.ActiveSignature >= len(help.Signatures) {
		help.ActiveSignature = 0
	}
	return help, err
}

// ActiveLabel returns the active signature and the byte interval of its active
// parameter. A missing or invalid parameter leaves the interval empty.
func (h SignatureHelp) ActiveLabel() (label string, start, end int) {
	if len(h.Signatures) == 0 {
		return "", 0, 0
	}
	active := h.ActiveSignature
	if active < 0 || active >= len(h.Signatures) {
		active = 0
	}
	sig := h.Signatures[active]
	param := h.ActiveParameter
	if sig.ActiveParameter != nil {
		param = *sig.ActiveParameter
	}
	if param < 0 || param >= len(sig.Parameters) {
		return sig.Label, 0, 0
	}
	var after int
	// A plain label may repeat. Search in parameter order so an earlier
	// parameter with the same label does not receive the active highlight.
	for i := 0; i <= param; i++ {
		start, end = sig.Parameters[i].span(sig.Label, after)
		if start < end {
			after = end
		}
	}
	return sig.Label, start, end
}

func (p ParameterInformation) span(label string, after int) (int, int) {
	var text string
	if json.Unmarshal(p.Label, &text) == nil && text != "" {
		if at := strings.Index(label[after:], text); at >= 0 {
			return after + at, after + at + len(text)
		}
		return 0, 0
	}
	var offsets []int
	if json.Unmarshal(p.Label, &offsets) != nil || len(offsets) != 2 || offsets[0] < 0 || offsets[0] >= offsets[1] {
		return 0, 0
	}
	start, end := utf16Boundary(label, offsets[0]), utf16Boundary(label, offsets[1])
	if start < 0 || end < 0 {
		return 0, 0
	}
	return start, end
}

func utf16Boundary(text string, offset int) int {
	for i, r := range text {
		if offset == 0 {
			return i
		}
		offset -= utf16.RuneLen(r)
		if offset < 0 {
			return -1
		}
	}
	if offset == 0 {
		return len(text)
	}
	return -1
}
