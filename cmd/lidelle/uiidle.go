package main

import (
	"time"

	"github.com/egoist/mygo/ui"
)

const caretIdle = 1500 * time.Millisecond

type windowActivity struct {
	at        time.Time
	x, y      float32
	over      bool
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
}

// idleFrame observes native input and stops the caret's frame timer after a
// quiet spell. This uses the window's frame clock, including in UI tests.
func (a *app) idleFrame(c *ui.Context, root ui.Element) {
	s := &a.activity
	now := c.Now()
	x, y, over := root.PointerPosition()
	suspended := a.blurred || c.Preferences().ReduceMotion
	if h, ok := a.host.(*desktop); ok && h.f != nil && h.f.win != nil {
		suspended = suspended || !h.f.win.IsFocused() || !windowUnoccluded(h.f.win)
	}
	if s.at.IsZero() || s.suspended && !suspended || over && (!s.over || x != s.x || y != s.y) {
		a.inputActivity(now)
	} else if native := c.LastCaretActivity(); !native.After(now) {
		a.inputActivity(native)
	}
	s.x, s.y, s.over, s.suspended = x, y, over, suspended
	activeFor := caretIdle
	if suspended {
		activeFor = 0
	}
	c.SetCaretBlink(s.at, activeFor)
}
