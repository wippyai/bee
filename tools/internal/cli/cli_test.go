package cli

import (
	"errors"
	"strings"
	"testing"
)

func TestStatusReportsTheExitCodeAndMessage(t *testing.T) {
	for _, c := range []struct {
		err     error
		code    int
		message string
	}{
		{nil, 0, ""},
		{errors.New("failed"), 1, "failed\n"},
		{Usage("usage: %s", "x"), 2, "usage: x\n"},
		{&Exit{Code: 7}, 7, ""},
	} {
		var out strings.Builder
		if code := Status(c.err, &out); code != c.code || out.String() != c.message {
			t.Errorf("Status(%v) = %d %q", c.err, code, out.String())
		}
	}
}
