// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
	"github.com/wippyai/bee/native/host"
	"github.com/wippyai/runtime/cmd/app"
)

func TestEveryPlanAnnouncesTheStateDirectory(t *testing.T) {
	isolatedConfig(t)
	for _, args := range [][]string{{}, {"node"}, {"claude"}} {
		state := t.TempDir()
		_, err := Component().Plan(context.Background(), app.Launch{Command: "bee", State: state, Op: app.OpRun, Args: args})
		require.NoError(t, err)
		require.Equal(t, state, host.AnnouncedState(), args)
	}
}
