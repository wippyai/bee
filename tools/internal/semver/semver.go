// SPDX-License-Identifier: MIT

// Package semver recognizes the release versions the tooling accepts.
package semver

import "regexp"

var pattern = regexp.MustCompile(`^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?$`)

// Valid reports a semantic version without the v prefix.
func Valid(version string) bool { return pattern.MatchString(version) }
