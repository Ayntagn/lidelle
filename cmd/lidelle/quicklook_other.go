//go:build !darwin

package main

func quickLookAvailable() bool { return false }

func (a *app) openQuickLook(string) {}
func (a *app) closeQuickLook() bool { return false }
