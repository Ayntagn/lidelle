//go:build !darwin

package main

import "github.com/egoist/mygo"

func windowUnoccluded(w *mygo.Window) bool { return w.IsVisible() && !w.IsMinimized() }
