//go:build !arm64

package pagedtext

func countASCII(data []byte) (cr, lf, pairs int64, ascii bool) {
	return countASCIITail(data, 0)
}
