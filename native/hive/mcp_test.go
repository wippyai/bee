// SPDX-License-Identifier: MIT
package hive

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
	app "github.com/wippyai/runtime/cmd/app"

	"github.com/wippyai/bee/native/mcpserve"
)

func TestMCPArguments(t *testing.T) {
	for _, tc := range []struct {
		args      []string
		name      string
		workspace string
	}{
		{[]string{"mcp", "connect"}, "External MCP client", ""},
		{[]string{"mcp", "connect", "--name", "Terminal Claude"}, "Terminal Claude", ""},
		{[]string{"mcp", "connect", "--workspace", "0190abcd1234567890abcdef12345678"}, "External MCP client", "0190abcd1234567890abcdef12345678"},
		{[]string{"mcp", "connect", "--name", "Project Claude", "--workspace", "proj_1:a-b.c"}, "Project Claude", "proj_1:a-b.c"},
		{[]string{"mcp", "connect", "--workspace", "proj_1", "--name", "Project Claude"}, "Project Claude", "proj_1"},
	} {
		name, workspace, err := connectArgs(tc.args)
		require.NoError(t, err, tc.args)
		require.Equal(t, tc.name, name)
		require.Equal(t, tc.workspace, workspace)
	}
	for _, args := range [][]string{
		{"mcp"},
		{"mcp", "other"},
		{"mcp", "connect", "--name"},
		{"mcp", "connect", "--name", ""},
		{"mcp", "connect", "--name", "bad\nname"},
		{"mcp", "connect", "--name", "a", "--name", "b"},
		{"mcp", "connect", "--workspace"},
		{"mcp", "connect", "--workspace", ""},
		{"mcp", "connect", "--workspace", "bad id"},
		{"mcp", "connect", "--workspace", "bad/id"},
		{"mcp", "connect", "--workspace", "bad\nid"},
		{"mcp", "connect", "--workspace", "a", "--workspace", "b"},
		{"mcp", "connect", "--traits", "all"},
		{"mcp", "connect", "extra"},
	} {
		_, _, err := connectArgs(args)
		require.Error(t, err, args)
	}
}

func TestMCPRequiresRunningNode(t *testing.T) {
	isolatedConfig(t)
	_, err := Component().Plan(context.Background(), app.Launch{Command: "bee", State: t.TempDir(), Op: app.OpRun, Args: []string{"mcp", "connect"}})
	require.ErrorContains(t, err, "running node")
}

func TestMCPUsesTransientClientOnFolderNode(t *testing.T) {
	dir := isolatedConfig(t)
	require.NoError(t, Init(dir))
	state := t.TempDir()
	node, _, err := loadNode(state)
	require.NoError(t, err)
	holdState(t, state)
	plan, err := Component().Plan(context.Background(), app.Launch{Command: "bee", State: state, Op: app.OpRun, Args: []string{"mcp", "connect", "--name", "Terminal Claude"}})
	require.NoError(t, err)
	require.True(t, plan.Transient)
	require.Equal(t, "mcp", plan.Command)
	require.Equal(t, []string{node.Name, "Terminal Claude", state}, plan.Args, "default home leaves plan args unchanged")
	require.NotNil(t, plan.Prepare)
	require.Nil(t, plan.Run)

	projectPlan, err := Component().Plan(context.Background(), app.Launch{Command: "bee", State: state, Op: app.OpRun, Args: []string{"mcp", "connect", "--name", "Project Claude", "--workspace", "0190abcd1234567890abcdef12345678"}})
	require.NoError(t, err)
	require.True(t, projectPlan.Transient)
	require.Equal(t, "mcp", projectPlan.Command)
	require.Equal(t, []string{node.Name, "Project Claude", state, "0190abcd1234567890abcdef12345678"}, projectPlan.Args, "explicit workspace is passed after folder state")
	require.NotNil(t, projectPlan.Prepare)
	require.Nil(t, projectPlan.Run)
}

func TestMCPOnStandaloneNodeNamesTheHive(t *testing.T) {
	isolatedConfig(t)
	state := t.TempDir()
	_, _, err := loadNode(state)
	require.NoError(t, err)
	holdState(t, state)
	_, err = Component().Plan(context.Background(), app.Launch{Command: "bee", State: state, Op: app.OpRun, Args: []string{"mcp", "connect"}})
	require.ErrorContains(t, err, "bee mcp connect")
	require.ErrorContains(t, err, "bee hive init")
	require.NotContains(t, err.Error(), "displays")
}

func TestMCPServeArguments(t *testing.T) {
	action, err := serveAction([]string{"mcp", "serve", "--action", "mcp.0190-abc_1:x"})
	require.NoError(t, err)
	require.Equal(t, "mcp.0190-abc_1:x", action)
	for _, args := range [][]string{
		{"mcp", "serve"},
		{"mcp", "serve", "--action"},
		{"mcp", "serve", "--action", ""},
		{"mcp", "serve", "--action", "bad/id"},
		{"mcp", "serve", "--action", "a", "extra"},
		{"mcp", "serve", "--name", "x"},
	} {
		_, err := serveAction(args)
		require.Error(t, err, args)
	}
}

func TestMCPServeRunsWithoutBootingANode(t *testing.T) {
	state := t.TempDir()
	plan, err := Component().Plan(context.Background(), app.Launch{Command: "bee", State: state, Op: app.OpRun, Args: []string{"mcp", "serve", "--action", "mcp.one"}})
	require.NoError(t, err)
	require.NotNil(t, plan.Run)
	require.Nil(t, plan.Prepare)
	require.False(t, plan.Transient)
}

func TestMCPServeNeedsAnAction(t *testing.T) {
	_, err := Component().Plan(context.Background(), app.Launch{Command: "bee", State: t.TempDir(), Op: app.OpRun, Args: []string{"mcp", "serve"}})
	require.ErrorContains(t, err, "bee mcp serve")
}

func TestANodeClearsAStaleGatewayEndpointWhenItPrepares(t *testing.T) {
	dir := isolatedConfig(t)
	require.NoError(t, Init(dir))
	state := t.TempDir()
	require.NoError(t, mcpserve.Publish(state, "127.0.0.1:1"))
	plan, err := Component().Plan(context.Background(), app.Launch{Command: "bee", State: state, Op: app.OpRun, Args: []string{"node"}})
	require.NoError(t, err)
	_, _, err = plan.Prepare(context.Background())
	require.NoError(t, err)
	_, err = mcpserve.Lookup(state)
	require.ErrorIs(t, err, mcpserve.ErrNoEndpoint)
}
