package pagedtext

func asciiMetrics(data []byte) (textMetrics, bool) {
	cr, lf, pairs, ok := countASCII(data)
	if !ok {
		return textMetrics{}, false
	}
	raw := int64(len(data))
	normalized := raw - pairs
	return textMetrics{raw, normalized, normalized, cr + lf - pairs}, true
}

// countASCIITail also handles a CR immediately before the remaining bytes.
func countASCIITail(data []byte, previous byte) (cr, lf, pairs int64, ascii bool) {
	for _, current := range data {
		switch {
		case current == '\r':
			cr++
		case current == '\n':
			lf++
			if previous == '\r' {
				pairs++
			}
		case current >= 0x80:
			return 0, 0, 0, false
		}
		previous = current
	}
	return cr, lf, pairs, true
}
