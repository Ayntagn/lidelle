//go:build !darwin && !linux

package fileio

import "io/fs"

func sameChangeTime(_, _ fs.FileInfo) bool { return true }
