package search

func asciiTextTail(data []byte) bool {
	for _, c := range data {
		if c == 0 || c >= 0x80 {
			return false
		}
	}
	return true
}

// Both needles are lowercase ASCII letters. Limit the possible starts so
// the second test can read the final byte of the candidate.
func foldPairTail(data []byte, distance int, first, last byte) int {
	for i := range len(data) - distance {
		if data[i]|0x20 == first && data[i+distance]|0x20 == last {
			return i
		}
	}
	return -1
}
