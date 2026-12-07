//go:build !darwin || ios || (!arm64 && !amd64)

package linediff

// CompareHunks returns line hunks for a file comparison.
func CompareHunks(a, b []string) []Hunk { return Hunks(a, b) }
