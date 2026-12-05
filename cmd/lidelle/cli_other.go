//go:build !darwin && !linux && !windows

package main

import "errors"

// commandLine reports whether Lidelle was started as the lidelle command,
// which there is none of here.
func commandLine() bool { return false }

func attachConsole() {}

func startApp([]string) error { return errors.New("the lidelle command is not supported here") }

func refreshCLI() {}
