package main

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/egoist/mygo/style"
	"github.com/egoist/mygo/ui"

	"lidelle/internal/bg"
	"lidelle/internal/lsp"
	"lidelle/locales"
)

const wave2aLSPTimeout = 5 * time.Second

// These sessions are owned by the UI thread and exist only while a command
// or a signature trigger is active. The welcome page and plain text have none.
var signatureHelps map[*app]*signatureHelpState

type wave2aLSPTarget struct {
	ed                   *editor
	server               *lspServer
	client               *lsp.Client
	root, path, language string
	version              uint64
	sel                  [2]int
	picks                int
}

func wave2aCodeEditor(d *editor) bool {
	if d == nil || !lspDocument(d.document) || d.buf == nil || d.preview != nil || d.longLine > 0 {
		return false
	}
	if d.language == "" {
		ext := filepath.Ext(d.path)
		if strings.EqualFold(ext, ".txt") || strings.EqualFold(ext, ".text") || strings.EqualFold(ext, ".log") {
			return false
		}
	}
	switch languageOf(d.document) {
	case "", "text", "plaintext":
		return false
	}
	return true
}

func (a *app) wave2aTarget(d *editor, s *lspServer, c *lsp.Client) wave2aLSPTarget {
	return wave2aLSPTarget{
		ed: d, server: s, client: c,
		root: a.root, path: d.path, language: languageOf(d.document),
		version: d.buf.Version(), sel: d.sel, picks: a.picksOpened,
	}
}

func (t wave2aLSPTarget) active(a *app) bool {
	return !a.blurred && !a.loadsClosed && a.focus == paneEditor && a.root == t.root && a.activeEditor() == t.ed &&
		a.picksOpened == t.picks && t.ed.path == t.path && t.ed.preview == nil &&
		!t.ed.locked() && !t.ed.composing && languageOf(t.ed.document) == t.language &&
		t.server.live() == t.client && t.server.current()
}

func (t wave2aLSPTarget) current(a *app) bool {
	return t.active(a) && t.ed.buf.Version() == t.version && t.ed.sel == t.sel &&
		(t.ed.pending == nil || *t.ed.pending == t.sel)
}

type signatureHelpState struct {
	target     wave2aLSPTarget
	seq        int
	cancel     context.CancelFunc
	help       *lsp.SignatureHelp
	label      string
	start, end int
	depth      int
	quote      rune
	escaped    bool
}

func (a *app) closeWave2ALSP() {
	a.closeSignatureHelp()
	a.closeQuickFix()
}

func (s *lspServer) watchWave2ALSP(a *app, c *lsp.Client) bool {
	lspServers.Lock()
	defer lspServers.Unlock()
	if lspServers.m[s.key] != s || s.live() != c {
		return false
	}
	if s.wave2a == nil {
		s.wave2a = make(map[*app]struct{})
	}
	s.wave2a[a] = struct{}{}
	return true
}

func (s *lspServer) unwatchWave2ALSP(a *app) {
	lspServers.Lock()
	defer lspServers.Unlock()
	delete(s.wave2a, a)
	if len(s.wave2a) == 0 {
		s.wave2a = nil
	}
}

func (s *lspServer) closeWave2ALSP() {
	lspServers.Lock()
	apps := s.wave2a
	s.wave2a = nil
	lspServers.Unlock()
	for a := range apps {
		a.post(func() {
			if help := signatureHelps[a]; help != nil && help.target.server == s {
				a.closeSignatureHelp()
			}
			if fix := quickFixes[a]; fix != nil && fix.target.server == s {
				a.closeQuickFix()
			}
		})
	}
}

func (a *app) closeSignatureHelp() {
	s := signatureHelps[a]
	if s == nil {
		return
	}
	delete(signatureHelps, a)
	if len(signatureHelps) == 0 {
		signatureHelps = nil
	}
	s.stopRequest()
	s.help, s.label = nil, ""
	s.target.server.unwatchWave2ALSP(a)
}

func (s *signatureHelpState) stopRequest() {
	if s.cancel != nil {
		s.cancel()
		s.cancel = nil
		s.seq++
	}
}

func (a *app) showSignatureHelp(d *editor) {
	if !wave2aCodeEditor(d) || d.locked() {
		a.wave2aNotice(locales.SignatureHelpUnavailable)
		return
	}
	if d.composing || d.sel[0] != d.sel[1] || len(d.cursors) > 0 {
		return
	}
	s := a.lspRunningFor(d.document)
	c := s.live()
	if c == nil || !c.SignatureHelpSupported() {
		a.wave2aNotice(locales.SignatureHelpUnavailable)
		return
	}
	a.requestSignatureHelp(d, s, c, lsp.SignatureHelpContext{TriggerKind: lsp.SignatureInvoked})
}

// signatureHelpInput runs after the text area has applied typing and updated
// its selection. Observe the inserted runes, not an old trigger uncovered by
// deleting text or moving the caret. Marked IME text never sends a request.
func (a *app) signatureHelpInput(d *editor, before ui.TextSnapshot, was [2]int, wasComposing bool) {
	if a.root == "" || d.composing || !d.area.Focused() || a.activeEditor() != d || a.blurred || d.locked() ||
		d.sel[0] != d.sel[1] || len(d.cursors) > 0 || !wave2aCodeEditor(d) || a.prefs().Vim && d.vim.mode != vimInsert {
		return
	}
	srv := a.lspRunningFor(d.document)
	cl := srv.live()
	if cl == nil || !cl.SignatureHelpSupported() {
		return
	}
	now := d.buf.Snapshot()
	from, caret := min(was[0], was[1]), d.sel[1]
	if before.Version() == now.Version() || caret > now.Len() {
		return
	}
	if wasComposing && caret == from && caret > 0 && now.Len() >= before.Len() {
		// An IME can commit its marked text without moving the caret.
		if caret <= before.Len() && before.Slice(caret-1, caret) == now.Slice(caret-1, caret) {
			return
		}
		from--
	} else if now.Len() < before.Len()-max(was[0], was[1])+caret {
		return
	}
	if caret <= from || caret-from > diffWindow {
		return
	}
	inserted := now.Slice(from, caret)
	last, n := utf8.DecodeLastRuneInString(inserted)
	char := inserted[len(inserted)-n:]
	s := signatureHelps[a]
	if s != nil {
		if s.target.ed != d || s.target.server != srv || s.target.sel != was || s.target.version != before.Version() ||
			!s.target.active(a) || s.leftCall(inserted) {
			a.closeSignatureHelp()
			s = nil
		} else {
			s.stopRequest()
			s.target.version, s.target.sel = now.Version(), d.sel
		}
	}
	showing := s != nil && s.help != nil
	if !cl.SignatureTrigger(char, showing) {
		if s != nil && !showing {
			a.closeSignatureHelp()
		}
		return
	}
	if s != nil && strings.ContainsRune("([{", last) {
		// The new call starts at this trigger, inside the preceding one.
		s.depth, s.quote, s.escaped = 0, 0, false
	}
	a.requestSignatureHelp(d, srv, cl, lsp.SignatureHelpContext{TriggerKind: lsp.SignatureCharacter, TriggerCharacter: char})
}

// Ordinary typing preserves the last answer while the caret advances inside
// a call. A closing delimiter outside a quoted or nested argument ends it.
func (s *signatureHelpState) leftCall(inserted string) bool {
	for _, r := range inserted {
		if s.quote != 0 {
			switch {
			case s.escaped:
				s.escaped = false
			case r == '\\' && s.quote != '`':
				s.escaped = true
			case r == s.quote:
				s.quote = 0
			}
			continue
		}
		switch r {
		case '"', '\'', '`':
			s.quote = r
		case '(', '[', '{':
			s.depth++
		case ')', ']', '}':
			if s.depth == 0 {
				return true
			}
			s.depth--
		}
	}
	return false
}

func (a *app) requestSignatureHelp(d *editor, server *lspServer, client *lsp.Client, trigger lsp.SignatureHelpContext) {
	s := signatureHelps[a]
	if s == nil || s.target.ed != d || s.target.server != server || !s.target.current(a) {
		a.closeWave2ALSP()
		if !server.watchWave2ALSP(a, client) {
			return
		}
		if signatureHelps == nil {
			signatureHelps = make(map[*app]*signatureHelpState)
		}
		s = &signatureHelpState{target: a.wave2aTarget(d, server, client)}
		signatureHelps[a] = s
	}
	s.stopRequest()
	trigger.IsRetrigger, trigger.ActiveHelp = s.help != nil, s.help
	ctx, cancel := context.WithTimeout(context.Background(), wave2aLSPTimeout)
	s.cancel = cancel
	seq, target := s.seq, s.target
	snap := d.buf.Snapshot()
	uri, pos := serverURI(target.path), lsp.Position(positionOf(snap, target.sel[1]))
	bg.Go(func() {
		defer cancel()
		var help lsp.SignatureHelp
		version, err := client.OpenContext(ctx, uri, target.language, snap.String())
		if err == nil {
			help, err = client.SignatureHelpAt(ctx, uri, pos, trigger)
		}
		if errors.Is(ctx.Err(), context.Canceled) {
			return
		}
		a.post(func() {
			if signatureHelps[a] != s || s.seq != seq {
				return
			}
			s.cancel = nil
			if !target.current(a) || err == nil && !client.DocumentAtVersion(uri, version) {
				a.closeSignatureHelp()
				return
			}
			s.label, s.start, s.end = help.ActiveLabel()
			if err != nil || s.label == "" {
				a.closeSignatureHelp()
				if trigger.TriggerKind == lsp.SignatureInvoked {
					message := locales.SignatureHelpNone
					if err != nil {
						message = locales.SignatureHelpFailed
					}
					a.tell(note{message: locales.Wave2A(message)})
				}
				return
			}
			s.help = &help
		})
	})
}

func (a *app) signatureHelpKey(d *editor, ev ui.InputEvent) bool {
	if ev.Key != ui.KeyEscape || ev.Mods != 0 {
		return false
	}
	s, fix := signatureHelps[a], quickFixes[a]
	if (s == nil || s.target.ed != d) && (fix == nil || fix.target.ed != d || fix.picker != 0) {
		return false
	}
	a.closeWave2ALSP()
	a.invalidate()
	return true
}

func (a *app) signatureHelpView() {
	ui.Dynamic(func() { a.uiChanges(); a.signatureHelpContent() })
}

func (a *app) signatureHelpContent() {
	c := ui.Current()
	s := signatureHelps[a]
	if s == nil {
		return
	}
	d := s.target.ed
	if !s.target.active(a) || !d.areaInput && !s.target.current(a) || len(d.cursors) > 0 || !d.area.Focused() {
		a.closeSignatureHelp()
		return
	}
	if s.help == nil {
		return
	}
	at, visible := a.hoverAnchor(&hoverCard{ed: d, at: d.sel[1]})
	if !visible {
		return
	}
	ws := c.Size().Get()
	w, h := ws.Width, ws.Height
	view := d.lastView
	x, width, edge, height, above := hoverPlace(at, view, w, 0)
	if menu := &a.completion; menu.ed == d && len(menu.items) > 0 {
		// Leave the side used by the completion list free.
		above = !completionAbove(at.Y-view.Y, at.Y+at.H-view.Y, completionHeight(len(menu.items)), view.H)
		if above {
			edge, height = at.Y-hoverGap, at.Y-hoverGap-view.Y-hoverMargin
		} else {
			edge, height = at.Y+at.H+hoverGap, view.Y+view.H-hoverMargin-at.Y-at.H-hoverGap
		}
		height = min(height, hoverMaxH)
	}
	if height < 20 {
		return
	}
	ui.Overlay(func() {
		box := a.floating(ui.Column().Key("signature-help").Style(style.Position(style.Absolute), style.Left(x), style.MaxWidth(width), style.MaxHeight(height), style.Padding(6, 10), style.Gap(4), style.Radius(8), style.Overflow(style.Clip)), false).
			Role(ui.RoleTooltip).Label(locales.Wave2A(locales.SignatureHelp))
		if above {
			box.Style(style.Bottom(h - edge))
		} else {
			box.Style(style.Top(edge))
		}
		box.Children(func() {
			if len(s.help.Signatures) > 1 {
				ui.Text(locales.Wave2A(locales.SignatureHelpOverload, s.help.ActiveSignature+1, len(s.help.Signatures))).
					Style(style.FontSize(11), style.TextColor(a.pal.muted))
			}
			font, p := a.font.family, a.pal
			active := ui.Span{Text: s.label[s.start:s.end], Style: style.Of(style.TextColor(p.accent), style.Background(p.accent.Alpha(0.16)), style.Radius(2))}
			ui.Spans([]ui.Span{{Text: s.label[:s.start], Style: style.TextColor(p.text)}, active, {Text: s.label[s.end:], Style: style.TextColor(p.text)}}).
				Style(style.Font(font), style.FontSize(a.font.size))
		})
	})
}
