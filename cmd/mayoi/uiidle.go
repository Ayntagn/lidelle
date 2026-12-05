package main

import (
	"reflect"
	"sync"
	"time"

	"github.com/egoist/mygo/ui"
)

const (
	caretBlink = 530 * time.Millisecond
	caretIdle  = 1500 * time.Millisecond
)

type windowActivity struct {
	at        time.Time
	x, y      float32
	over      bool
	suspended bool
	steady    time.Time // fake blink start only while the native caret is steady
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
	clock := nativeBlinkClock(c)
	if s.at.IsZero() || s.suspended && !suspended || over && (!s.over || x != s.x || y != s.y) {
		a.inputActivity(now)
	} else if clock != nil && !clock.Equal(s.steady) && !clock.After(now) {
		a.inputActivity(*clock)
	}
	s.x, s.y, s.over, s.suspended = x, y, over, suspended
	if !suspended && now.Sub(s.at) < caretIdle {
		if clock != nil {
			*clock = s.at
		}
		c.After(caretIdle - now.Sub(s.at))
		return
	}
	if clock != nil {
		// The pinned MyGo caret draws for even phases and stops scheduling
		// at 30s. Phase 60 keeps its native geometry, color and IME state.
		s.steady = now.Add(-60 * caretBlink)
		*clock = s.steady
	}
}

type blinkFields struct {
	engine, start int
	ok            bool
}

// The pinned sorrycc/mygo fork has no public caret-idle switch. Resolve the
// exact field by name and type, with the native behavior as the fallback
// if an upgraded dependency no longer has this layout.
var mygoBlinkFields = sync.OnceValue(func() blinkFields {
	t := reflect.TypeFor[ui.Context]()
	engine, ok := t.FieldByName("rt")
	if !ok || engine.Type.Kind() != reflect.Pointer {
		return blinkFields{}
	}
	t = engine.Type.Elem()
	if t.Kind() != reflect.Struct || t.PkgPath() != "github.com/egoist/mygo/ui" || t.Name() != "engine" {
		return blinkFields{}
	}
	start, ok := t.FieldByName("blinkStart")
	if !ok || start.Type != reflect.TypeFor[time.Time]() || len(engine.Index) != 1 || len(start.Index) != 1 {
		return blinkFields{}
	}
	return blinkFields{engine.Index[0], start.Index[0], true}
})

func nativeBlinkClock(c *ui.Context) *time.Time {
	fields := mygoBlinkFields()
	if !fields.ok || c == nil {
		return nil
	}
	engine := reflect.ValueOf(c).Elem().Field(fields.engine)
	if engine.IsNil() {
		return nil
	}
	return (*time.Time)(engine.Elem().Field(fields.start).Addr().UnsafePointer())
}
