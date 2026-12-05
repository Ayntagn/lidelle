package fileio

import "golang.org/x/sys/unix"

// CloneFileDescriptor clones an open inode, even if its path is replaced.
func CloneFileDescriptor(fd uintptr, path string) error {
	return unix.Fclonefileat(int(fd), unix.AT_FDCWD, path, 0)
}
