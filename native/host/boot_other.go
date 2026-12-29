// SPDX-License-Identifier: MIT

//go:build !linux && !darwin && !windows

package host

var systemBootID func() (string, error)
