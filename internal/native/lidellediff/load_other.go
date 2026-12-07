//go:build !darwin || ios || (!arm64 && !amd64)

package lidellediff

func loadMyers() myersFunc { return nil }
