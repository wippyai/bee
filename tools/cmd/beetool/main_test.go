package main

import (
	"io"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
)

func TestUnknownCommandsExitWithUsageStatus(t *testing.T) {
	for _, args := range [][]string{nil, {"absent"}} {
		if code := cli.Status(run(args), io.Discard); code != 2 {
			t.Errorf("%v: status %d", args, code)
		}
	}
}
