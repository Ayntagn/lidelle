package lsp

import (
	"context"
	"encoding/json"
)

// DocumentSymbol covers the hierarchical and flat replies supported by
// textDocument/documentSymbol.
type DocumentSymbol struct {
	Name      string           `json:"name"`
	Detail    string           `json:"detail,omitempty"`
	Kind      int              `json:"kind"`
	Selection *Range           `json:"selectionRange"`
	Location  *Location        `json:"location"`
	Children  []DocumentSymbol `json:"children,omitempty"`
}

func (c *Client) SupportsDocumentSymbols() bool { return c.caps.DocumentSymbols }

func (c *Client) DocumentSymbols(ctx context.Context, uri string) ([]DocumentSymbol, error) {
	result, err := c.Call(ctx, "textDocument/documentSymbol", map[string]any{
		"textDocument": map[string]string{"uri": uri},
	})
	if err != nil {
		return nil, err
	}
	var symbols []DocumentSymbol
	err = json.Unmarshal(result, &symbols)
	return symbols, err
}

// WorkspaceSymbol is a named declaration in any file of the workspace.
type WorkspaceSymbol struct {
	Name          string   `json:"name"`
	ContainerName string   `json:"containerName,omitempty"`
	Location      Location `json:"location"`
}

func (c *Client) SupportsWorkspaceSymbols() bool { return c.caps.WorkspaceSymbols }

func (c *Client) WorkspaceSymbols(ctx context.Context, query string) ([]WorkspaceSymbol, error) {
	res, err := c.Call(ctx, "workspace/symbol", map[string]string{"query": query})
	if err != nil {
		return nil, err
	}
	var syms []WorkspaceSymbol
	err = json.Unmarshal(res, &syms)
	return syms, err
}
