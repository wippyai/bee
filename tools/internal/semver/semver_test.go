package semver

import "testing"

func TestValid(t *testing.T) {
	for _, version := range []string{"0.2.0", "1.0.0-alpha.1", "0.2.0-dev"} {
		if !Valid(version) {
			t.Error(version)
		}
	}
	for _, version := range []string{"", "v1.0.0", "1.0", "01.0.0", "1.0.0+x", "1.0.0\n", "../../bad"} {
		if Valid(version) {
			t.Error(version)
		}
	}
}
