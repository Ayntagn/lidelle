//go:build !arm64

package search

import (
	"encoding/binary"
	"math/bits"
)

func isASCIIText(data []byte) bool {
	const ones = 0x0101010101010101
	const high = 0x8080808080808080
	for len(data) >= 8 {
		word := binary.LittleEndian.Uint64(data)
		if ((word-ones)|word)&high != 0 {
			return false
		}
		data = data[8:]
	}
	return asciiTextTail(data)
}

func indexFoldPair(data []byte, distance int, first, last byte) int {
	const ones = 0x0101010101010101
	const high = 0x8080808080808080
	const fold = 0x2020202020202020
	a, b := uint64(first)*ones, uint64(last)*ones
	i := 0
	for ; len(data)-i-distance >= 8; i += 8 {
		x := (binary.LittleEndian.Uint64(data[i:]) | fold) ^ a
		y := (binary.LittleEndian.Uint64(data[i+distance:]) | fold) ^ b
		v := x | y
		if matches := (v - ones) &^ v & high; matches != 0 {
			return i + bits.TrailingZeros64(matches)/8
		}
	}
	if match := foldPairTail(data[i:], distance, first, last); match >= 0 {
		return i + match
	}
	return -1
}
