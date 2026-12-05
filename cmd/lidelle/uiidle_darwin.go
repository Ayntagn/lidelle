package main

import (
	"github.com/ebitengine/purego/objc"
	"github.com/egoist/mygo"
)

var occlusionStateSelector = objc.RegisterName("occlusionState")

func windowUnoccluded(w *mygo.Window) bool {
	// NSWindowOcclusionStateVisible is set for a wholly or partly visible
	// window, including a window alongside a different app's focused one.
	const visible = 1 << 1
	return uintptr(objc.ID(w.NativeHandle()).Send(occlusionStateSelector))&visible != 0
}
