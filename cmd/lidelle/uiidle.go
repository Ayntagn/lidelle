package main

import (
	"time"

	"github.com/egoist/mygo/ui"
)

const (
	caretIdle  = 1500 * time.Millisecond
	caretPhase = 530 * time.Millisecond
)

type windowActivity struct {
	at        time.Time
	suspended bool
}

func (a *app) inputActivity(now time.Time) {
	if now.IsZero() || !now.After(a.activity.at) {
		return
	}
	a.activity.at = now
	if h, ok := a.host.(*desktop); ok {
		h.m.reclaim.Activity()
	}
	a.invalidate()
}

// caretVisible is called by a focused editor's painter. Once the caret
// settles, the paint callback has no pending wakeup until the next edit.
func (a *app) caretVisible(p *ui.Painter) bool {
	elapsed := p.Now().Sub(a.activity.at)
	if a.blurred || a.activity.suspended || elapsed < 0 || elapsed >= caretIdle {
		return true
	}
	phase := elapsed / caretPhase
	if next := (phase + 1) * caretPhase; next < caretIdle {
		p.RepaintAfter(next - elapsed)
	}
	return phase%2 == 0
}
