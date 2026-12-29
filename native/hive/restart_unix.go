//go:build unix

// SPDX-License-Identifier: MIT

package hive

import (
	"os"
	"syscall"
)

// replaceProcess execs path in this process, closing descriptors and locks.
func replaceProcess(path string, args []string) error {
	return syscall.Exec(path, args, os.Environ())
}

func interruptSelf() {
	_ = syscall.Kill(os.Getpid(), syscall.SIGTERM)
}
