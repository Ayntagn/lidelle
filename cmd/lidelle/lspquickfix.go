package main

import (
	"context"
	"encoding/json"
	"errors"
	"strings"

	"lidelle/internal/bg"
	"lidelle/internal/lsp"
	"lidelle/locales"
)

var quickFixes map[*app]*quickFixRequest // UI thread, empty when no quick fix is active

type quickFixRequest struct {
	target      wave2aLSPTarget
	uri         string
	wireVersion int
	picker      int
	cancel      context.CancelFunc
	receive     func() // a reply waits for the frame to verify focus before it acts
}

type quickFixChoice struct {
	action  lsp.QuickFixAction
	edits   []lsp.TextEdit
	reason  string
	resolve bool
}

func (a *app) showQuickFix(d *editor) {
	if !wave2aCodeEditor(d) || d.locked() {
		a.wave2aNotice(locales.QuickFixUnavailable)
		return
	}
	if d.composing {
		return
	}
	server := a.lspRunningFor(d.document)
	client := server.live()
	if client == nil || !client.CodeActionsSupported(lsp.QuickFix) {
		a.wave2aNotice(locales.QuickFixUnavailable)
		return
	}
	a.closeWave2ALSP()
	if !server.watchWave2ALSP(a, client) {
		return
	}
	if quickFixes == nil {
		quickFixes = make(map[*app]*quickFixRequest)
	}
	q := &quickFixRequest{target: a.wave2aTarget(d, server, client), uri: serverURI(d.path)}
	quickFixes[a] = q
	ctx, cancel := context.WithTimeout(context.Background(), wave2aLSPTimeout)
	q.cancel = cancel
	snap, sel, language := d.buf.Snapshot(), d.sel, q.target.language
	span := lsp.Range{
		Start: lsp.Position(positionOf(snap, min(sel[0], sel[1]))),
		End:   lsp.Position(positionOf(snap, max(sel[0], sel[1]))),
	}
	bg.Go(func() {
		defer cancel()
		var actions []lsp.QuickFixAction
		version, err := client.OpenContext(ctx, q.uri, language, snap.String())
		if err == nil {
			actions, err = client.QuickFixes(ctx, q.uri, version, span)
		}
		if errors.Is(ctx.Err(), context.Canceled) {
			return
		}
		a.queueQuickFixReply(q, func() { a.receiveQuickFix(q, version, actions, err) })
	})
}

func (a *app) queueQuickFixReply(q *quickFixRequest, receive func()) {
	a.post(func() {
		if quickFixes[a] == q {
			q.cancel, q.receive = nil, receive
		}
	})
}

func (a *app) closeQuickFix() {
	q := quickFixes[a]
	if q == nil {
		return
	}
	delete(quickFixes, a)
	if len(quickFixes) == 0 {
		quickFixes = nil
	}
	q.target.server.unwatchWave2ALSP(a)
	if q.cancel != nil {
		q.cancel()
		q.cancel = nil
	}
	q.receive = nil
	if q.picker != 0 && a.picksOpened == q.picker && a.pluginPick.open {
		// A tab change or a competing UI element already owns focus.
		if done := a.replacePluginPicker(pluginPicker{}); done != nil {
			done(-1)
		}
	}
}

func (a *app) followQuickFix(returningFocus *quickFixRequest) {
	q := quickFixes[a]
	if q == nil {
		return
	}
	if q.target.ed.areaInput || q.target.ed.pending != nil {
		return
	}
	if !q.current(a) || q.picker == 0 && q != returningFocus && !q.target.ed.focusNext && !q.target.ed.area.Focused() {
		a.closeQuickFix()
		return
	}
	if receive := q.receive; receive != nil {
		q.receive = nil
		receive()
	}
}

func (q *quickFixRequest) current(a *app) bool {
	return q.target.current(a) &&
		(q.wireVersion == 0 || q.target.client.DocumentAtVersion(q.uri, q.wireVersion))
}

func (a *app) receiveQuickFix(q *quickFixRequest, version int, actions []lsp.QuickFixAction, err error) {
	q.wireVersion = version
	current := q.current(a)
	if err != nil || !current || len(actions) == 0 {
		a.closeQuickFix()
		switch {
		case errors.Is(err, lsp.ErrWorkspaceEditVersion) || err == nil && !current:
			a.wave2aNotice(locales.QuickFixStale)
		case err != nil:
			a.wave2aNotice(locales.QuickFixFailed)
		default:
			a.wave2aNotice(locales.QuickFixNone)
		}
		return
	}
	items := make([]pickItem, len(actions))
	choices := make([]quickFixChoice, len(actions))
	for i, action := range actions {
		choice := quickFixOption(q, action, true)
		choices[i] = choice
		description := ""
		if action.Preferred {
			description = locales.Wave2A(locales.QuickFixPreferred)
		}
		if choice.reason != "" {
			if description != "" {
				description += " · "
			}
			description += locales.Wave2A(locales.QuickFixDisabled)
		}
		items[i] = pickItem{Label: action.Title, Description: description, Detail: choice.reason}
	}
	q.picker = a.picksOpened + 1
	q.target.picks = q.picker
	a.openPluginPicker(items, locales.Wave2A(locales.QuickFix), func(i int) {
		if quickFixes[a] != q {
			return
		}
		q.picker = 0
		if i < 0 || !q.current(a) {
			a.closeQuickFix()
			return
		}
		choice := choices[i]
		if choice.resolve {
			a.resolveQuickFix(q, choice.action)
			return
		}
		a.applyQuickFix(q, choice)
	})
}

func quickFixOption(q *quickFixRequest, action lsp.QuickFixAction, canResolve bool) quickFixChoice {
	if action.Disabled != nil {
		reason := firstLine(action.Disabled.Reason)
		if reason == "" {
			reason = locales.Wave2A(locales.QuickFixDisabled)
		}
		return quickFixChoice{reason: reason}
	}
	edits, err := action.TextEdits(q.uri, q.wireVersion)
	if err == nil {
		return quickFixChoice{edits: edits}
	}
	if errors.Is(err, lsp.ErrQuickFixNoEdit) && canResolve && action.Edit == nil && q.target.client.QuickFixResolveSupported() {
		return quickFixChoice{action: action, resolve: true}
	}
	message := locales.QuickFixInvalid
	switch {
	case errors.Is(err, lsp.ErrQuickFixCommand):
		message = locales.QuickFixCommand
	case errors.Is(err, lsp.ErrWorkspaceEditForeign):
		message = locales.QuickFixForeign
	case errors.Is(err, lsp.ErrWorkspaceEditResource):
		message = locales.QuickFixResource
	case errors.Is(err, lsp.ErrWorkspaceEditUnsupported):
		message = locales.QuickFixUnsupported
	case errors.Is(err, lsp.ErrWorkspaceEditVersion):
		message = locales.QuickFixStale
	case errors.Is(err, lsp.ErrQuickFixNoEdit):
		message = locales.QuickFixNoEdit
	}
	return quickFixChoice{reason: locales.Wave2A(message)}
}

func (a *app) resolveQuickFix(q *quickFixRequest, action lsp.QuickFixAction) {
	ctx, cancel := context.WithTimeout(context.Background(), wave2aLSPTimeout)
	q.cancel = cancel
	bg.Go(func() {
		defer cancel()
		resolved, err := q.target.client.ResolveQuickFix(ctx, action)
		if errors.Is(ctx.Err(), context.Canceled) {
			return
		}
		a.queueQuickFixReply(q, func() {
			if err != nil {
				a.closeQuickFix()
				a.wave2aNotice(locales.QuickFixFailed)
				return
			}
			a.applyQuickFix(q, quickFixOption(q, resolved, false))
		})
	})
}

func (a *app) applyQuickFix(q *quickFixRequest, choice quickFixChoice) {
	a.closeQuickFix()
	if !q.current(a) {
		return
	}
	if choice.reason != "" {
		a.tell(note{message: choice.reason})
		return
	}
	d := q.target.ed
	snap := d.buf.Snapshot()
	if validateSourceEdits(snap, choice.edits) != nil {
		a.wave2aNotice(locales.QuickFixInvalid)
		return
	}
	d.endSnippet()
	for i := range choice.edits {
		text := strings.ReplaceAll(choice.edits[i].NewText, "\r\n", "\n")
		choice.edits[i].NewText = strings.ReplaceAll(text, "\r", "\n")
	}
	data, _ := json.Marshal(lspEdits(choice.edits))
	a.applyFormat(d, snap, data)
	if d.buf.Version() != snap.Version() {
		a.invalidate()
	}
}
