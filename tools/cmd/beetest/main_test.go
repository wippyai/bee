//go:build linux

package main

import (
	"io"
	"testing"

	"github.com/wippyai/bee/tools/internal/cli"
)

func TestTheProgramNameSelectsTheProcessGuard(t *testing.T) {
	for _, call := range []struct {
		name string
		args []string
	}{{"beetest", nil}, {"beetest", []string{"absent"}}, {"/shard/process-guard", []string{"absent"}}} {
		if code := cli.Status(run(call.name, call.args), io.Discard); code != 2 {
			t.Errorf("%s %v: status %d", call.name, call.args, code)
		}
	}
}
