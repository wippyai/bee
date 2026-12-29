//go:build unix

// SPDX-License-Identifier: MIT

package hive

import (
	"os"
	"syscall"
)

// tryLock takes a non-blocking exclusive lock held until close or exit.
func tryLock(file *os.File) bool {
	return syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) == nil
}
