package pagedtext

func countASCII(data []byte) (cr, lf, pairs int64, ascii bool) {
	prefix := len(data) &^ 15
	if prefix == 0 {
		return countASCIITail(data, 0)
	}
	cr, lf, pairs, ascii = countASCIIVectors(data[:prefix])
	if !ascii || prefix == len(data) {
		return cr, lf, pairs, ascii
	}
	tailCR, tailLF, tailPairs, ascii := countASCIITail(data[prefix:], data[prefix-1])
	return cr + tailCR, lf + tailLF, pairs + tailPairs, ascii
}

// countASCIIVectors accepts a slice whose length is a multiple of 16.
//
//go:noescape
func countASCIIVectors(data []byte) (cr, lf, pairs int64, ascii bool)
