package pagedtext

import "golang.org/x/sys/unix"

// The transient buffers for a parallel build add up to several MiB. Give
// their pages back when the workers finish, even when the editor goes idle
// before the Go heap would collect them.
func parallelIndexBuffer() ([]byte, func()) {
	data, err := unix.Mmap(-1, 0, parallelIndexBufferBytes, unix.PROT_READ|unix.PROT_WRITE, unix.MAP_PRIVATE|unix.MAP_ANON)
	if err != nil {
		return make([]byte, parallelIndexBufferBytes), nil
	}
	return data, func() { _ = unix.Munmap(data) }
}
