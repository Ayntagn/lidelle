package main

import (
	"runtime"

	"github.com/egoist/mygo"
	"github.com/egoist/mygo/ui"
)

func (a *app) wantsSidebarVibrancy() bool {
	if runtime.GOOS != "darwin" || !a.settings.SidebarVibrancy || a.window.SidebarClosed {
		return false
	}
	if h, ok := a.host.(*desktop); ok && h.f != nil && h.f.win != nil {
		return !mygo.Theme.Preferences().ReduceTransparency
	}
	return true
}

func (a *app) syncSidebarVibrancy() {
	h, ok := a.host.(*desktop)
	if !ok || h.f == nil || h.f.win == nil {
		return
	}
	want := a.wantsSidebarVibrancy()
	if h.f.sidebarVibrancy == want {
		return
	}
	h.f.sidebarVibrancy = want
	material := mygo.VibrancyNone
	if want {
		material = mygo.VibrancySidebar
	}
	h.f.win.SetVibrancy(material)
}

func (a *app) showsSidebarVibrancy(c *ui.Context) bool {
	return a.wantsSidebarVibrancy() && c.Vibrancy()
}
