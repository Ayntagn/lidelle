//go:build !darwin

package pagedtext

func parallelIndexBuffer() ([]byte, func()) {
	return make([]byte, parallelIndexBufferBytes), nil
}
