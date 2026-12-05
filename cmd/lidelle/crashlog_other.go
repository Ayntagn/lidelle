//go:build !darwin

package main

// keepSystemCrashes keeps the system's reports of Lidelle's crashes, which
// only macOS writes.
func keepSystemCrashes(dir string) {}
