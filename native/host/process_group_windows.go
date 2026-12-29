// SPDX-License-Identifier: MIT

package host

// processGroupPresent: Windows has no process groups.
func processGroupPresent(int) (bool, error) {
	return false, errGroupUnsupported
}
