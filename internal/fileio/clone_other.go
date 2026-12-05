//go:build !darwin

package fileio

import "errors"

func CloneFileDescriptor(_ uintptr, _ string) error {
	return errors.ErrUnsupported
}
