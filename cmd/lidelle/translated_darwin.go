package main

import "golang.org/x/sys/unix"

func isTranslated() bool {
	v, err := unix.SysctlUint32("sysctl.proc_translated")
	return err == nil && v == 1
}
