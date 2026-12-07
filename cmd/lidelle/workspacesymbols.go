package main

import (
	"context"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"lidelle/internal/bg"
	"lidelle/internal/lsp"
	"lidelle/locales"
)

func (a *app) askWorkspaceSymbol() {
	a.prompt = &prompt{title: locales.CmdGoWorkspaceSymbol(), hint: locales.WorkspaceSymbolQuery(), done: func(value string) string {
		query := strings.TrimSpace(value)
		if query == "" {
			return locales.WorkspaceSymbolQuery()
		}
		a.findWorkspaceSymbols(query)
		return ""
	}}
}

// findWorkspaceSymbols searches the running language servers of this project.
func (a *app) findWorkspaceSymbols(query string) {
	a.cancelWorkspaceSymbols()
	root := a.root
	lspServers.Lock()
	var servers []*lspServer
	for _, s := range lspServers.m {
		if s.root == root {
			if c := s.live(); c != nil && c.SupportsWorkspaceSymbols() {
				servers = append(servers, s)
			}
		}
	}
	lspServers.Unlock()
	if len(servers) == 0 {
		a.tell(note{message: locales.WorkspaceSymbolNoServer()})
		return
	}
	slices.SortFunc(servers, func(a, b *lspServer) int { return strings.Compare(a.key, b.key) })
	ctx, cancel := context.WithCancel(context.Background())
	a.workspaceSymbolCancel = cancel
	bg.Go(func() {
		defer recoverCrash()
		request, stop := context.WithTimeout(ctx, 3*time.Second)
		defer stop()
		replies := make([][]lsp.WorkspaceSymbol, len(servers))
		var wg sync.WaitGroup
		for i, s := range servers {
			wg.Go(func() {
				if c := s.live(); c != nil {
					replies[i], _ = c.WorkspaceSymbols(request, query)
				}
			})
		}
		wg.Wait()
		a.post(func() {
			if ctx.Err() == nil && a.root == root && !a.loadsClosed {
				a.showWorkspaceSymbols(root, replies)
			}
		})
	})
}

func (a *app) cancelWorkspaceSymbols() {
	if a.workspaceSymbolCancel != nil {
		a.workspaceSymbolCancel()
		a.workspaceSymbolCancel = nil
	}
}

func (a *app) showWorkspaceSymbols(root string, replies [][]lsp.WorkspaceSymbol) {
	a.cancelWorkspaceSymbols()
	var places []lsp.Location
	var paths []string
	var items []pickItem
	seen := map[lsp.Location]bool{}
	for _, reply := range replies {
		for _, s := range reply {
			path := serverPath(root, s.Location.URI)
			if path == "" || s.Name == "" || seen[s.Location] {
				continue
			}
			seen[s.Location] = true
			places = append(places, s.Location)
			paths = append(paths, path)
			items = append(items, pickItem{Label: s.Name, Description: a.relOrPath(path) + ":" + strconv.Itoa(s.Location.Range.Start.Line+1),
				Detail: s.ContainerName})
			if len(items) >= 200 {
				break
			}
		}
		if len(items) >= 200 {
			break
		}
	}
	if len(items) == 0 {
		a.tell(note{message: locales.SymbolNoMatches()})
		return
	}
	a.openPluginPicker(items, locales.CmdGoWorkspaceSymbol(), func(i int) {
		if i >= 0 && a.root == root {
			a.goToLocation(paths[i], places[i])
		}
	})
	a.pluginPick.icon = iconHash()
}
