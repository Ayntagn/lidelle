package search

func isASCIIText(data []byte) bool {
	prefix := len(data) &^ 63
	return (prefix == 0 || asciiTextVectors(data[:prefix])) && asciiTextTail(data[prefix:])
}

func indexFoldPair(data []byte, distance int, first, last byte) int {
	prefix := (len(data) - distance) &^ 31
	if prefix != 0 {
		if match := foldPairVectors(data, prefix, distance, first, last); match >= 0 {
			return match
		}
	}
	if match := foldPairTail(data[prefix:], distance, first, last); match >= 0 {
		return prefix + match
	}
	return -1
}

//go:noescape
func asciiTextVectors(data []byte) bool

//go:noescape
func foldPairVectors(data []byte, n, distance int, first, last byte) int
