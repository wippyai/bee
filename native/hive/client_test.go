// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"os"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	app "github.com/wippyai/runtime/cmd/app"
)

func TestClientDesktopUsesTheRunningFolderNodeWithoutFallback(t *testing.T) {
	dir := isolatedConfig(t)
	require.NoError(t, Init(dir))
	hive, err := ReadHive(dir)
	require.NoError(t, err)
	state := t.TempDir()
	_, folderNode, err := Prepare(dir, state, hive, &Members{})
	require.NoError(t, err)
	holdState(t, state)

	const desktopID = "0198f1c2-0000-7000-8000-0000000000aa"
	plan, err := Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   state,
		Op:      app.OpRun,
		Args:    []string{"client", "--desktop", desktopID},
	})
	require.NoError(t, err)
	require.True(t, plan.Transient)
	require.Equal(t, clientCommand, plan.Command)
	require.Equal(t, []string{folderNode, "--desktop", desktopID}, plan.Args)
}

func TestClientDesktopRequiresARunningFolderNodeUnlessNodeIsExplicit(t *testing.T) {
	dir := isolatedConfig(t)
	require.NoError(t, Init(dir))
	hive, err := ReadHive(dir)
	require.NoError(t, err)

	const desktopID = "0198f1c2-0000-7000-8000-0000000000aa"
	_, err = Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   t.TempDir(),
		Op:      app.OpRun,
		Args:    []string{"client", "--desktop", desktopID},
	})
	require.ErrorContains(t, err, "needs a running node")

	_, peerNode, err := Prepare(dir, t.TempDir(), hive, &Members{})
	require.NoError(t, err)

	// Explicit --node works even without a running node in this folder.
	plan, err := Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   t.TempDir(),
		Op:      app.OpRun,
		Args:    []string{"client", "--node", peerNode, "--desktop", desktopID},
	})
	require.NoError(t, err)
	require.True(t, plan.Transient)
	require.Equal(t, clientCommand, plan.Command)
	require.Equal(t, []string{peerNode, "--desktop", desktopID}, plan.Args)

	// Flag order does not matter.
	plan, err = Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   t.TempDir(),
		Op:      app.OpRun,
		Args:    []string{"client", "--desktop", desktopID, "--node", peerNode},
	})
	require.NoError(t, err)
	require.Equal(t, []string{peerNode, "--desktop", desktopID}, plan.Args)

	// Explicit --node alone targets that node without discovery fallback.
	plan, err = Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   t.TempDir(),
		Op:      app.OpRun,
		Args:    []string{"client", "--node", peerNode},
	})
	require.NoError(t, err)
	require.Equal(t, []string{peerNode}, plan.Args)
}

func TestClientExplicitNodeOverridesFolderNodeAndChecksTrust(t *testing.T) {
	dir := isolatedConfig(t)
	require.NoError(t, Init(dir))
	hive, err := ReadHive(dir)
	require.NoError(t, err)

	state := t.TempDir()
	_, folderNode, err := Prepare(dir, state, hive, &Members{})
	require.NoError(t, err)
	holdState(t, state)
	_, peerNode, err := Prepare(dir, t.TempDir(), hive, &Members{})
	require.NoError(t, err)
	require.NotEqual(t, folderNode, peerNode)

	const desktopID = "0198f1c2-0000-7000-8000-0000000000ab"
	plan, err := Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   state,
		Op:      app.OpRun,
		Args:    []string{"client", "--node", peerNode, "--desktop", desktopID},
	})
	require.NoError(t, err)
	require.Equal(t, []string{peerNode, "--desktop", desktopID}, plan.Args)

	// Untrusted local node without a published key is refused before boot.
	const unknownNode = "bee-0123456789abcdef0123456789abcdef"
	_, err = Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   state,
		Op:      app.OpRun,
		Args:    []string{"client", "--node", unknownNode, "--desktop", desktopID},
	})
	require.ErrorContains(t, err, "not a trusted node")

	// UUIDv5 adopted node ids are accepted when published.
	const adoptedNode = "793c2287-0ef9-5880-89ae-881bade4c960"
	pub, err := os.ReadFile(dir + "/" + nodesDir + "/" + peerNode + keySuffix)
	require.NoError(t, err)
	require.NoError(t, writeFile(dir+"/"+nodesDir+"/"+adoptedNode+keySuffix, pub))
	plan, err = Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   state,
		Op:      app.OpRun,
		Args:    []string{"client", "--node", adoptedNode, "--desktop", desktopID},
	})
	require.NoError(t, err)
	require.Equal(t, []string{adoptedNode, "--desktop", desktopID}, plan.Args)

	// In a multi-machine hive, a remote node may not have a local key file yet.
	hive.Advertise = "127.0.0.1"
	hive.Seeds = []string{"127.0.0.1:40009"}
	require.NoError(t, WriteHive(dir, *hive))
	plan, err = Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   state,
		Op:      app.OpRun,
		Args:    []string{"client", "--node", unknownNode, "--desktop", desktopID},
	})
	require.NoError(t, err)
	require.Equal(t, []string{unknownNode, "--desktop", desktopID}, plan.Args)
}

func TestClientRejectsMalformedAndDuplicateFlags(t *testing.T) {
	dir := isolatedConfig(t)
	require.NoError(t, Init(dir))
	const validNode = "bee-0123456789abcdef0123456789abcdef"
	const validDesktop = "0198f1c2-0000-7000-8000-0000000000aa"
	cases := [][]string{
		{"client", "--desktop"},
		{"client", "--node"},
		{"client", "--desktop", validDesktop, "--desktop", validDesktop},
		{"client", "--node", validNode, "--node", validNode},
		{"client", "--desktop=" + validDesktop},
		{"client", "--node=" + validNode},
		{"client", "--unknown", "value"},
		{"client", "extra"},
		{"client", "--desktop", validDesktop, "extra"},
		{"client", "--desktop", "--node"},
		{"client", "--desktop", ""},
		{"client", "--desktop", "bad/id"},
		{"client", "--desktop", "bad\nid"},
		{"client", "--desktop", strings.Repeat("a", 161)},
		{"client", "--node", "bee-client-0123456789abcdef0123456789abcdef"},
		{"client", "--node", "not-a-node"},
		{"client", "--node", "../hive"},
	}
	for _, args := range cases {
		t.Run(strings.Join(args, " "), func(t *testing.T) {
			_, err := Component().Plan(context.Background(), app.Launch{
				Command: "bee",
				State:   t.TempDir(),
				Op:      app.OpRun,
				Args:    args,
			})
			require.Error(t, err)
			require.Contains(t, err.Error(), "bee client:")
		})
	}
}

func TestClientDesktopOutsideHiveRefusesWithHiveHint(t *testing.T) {
	isolatedConfig(t)
	_, err := Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   t.TempDir(),
		Op:      app.OpRun,
		Args:    []string{"client", "--desktop", "0198f1c2-0000-7000-8000-0000000000aa"},
	})
	require.ErrorContains(t, err, "bee hive init")
}

func TestAppInvocationWithDesktopFlagIsPreserved(t *testing.T) {
	dir := isolatedConfig(t)
	require.NoError(t, Init(dir))
	hive, err := ReadHive(dir)
	require.NoError(t, err)
	state := t.TempDir()
	_, node, err := Prepare(dir, state, hive, &Members{})
	require.NoError(t, err)
	holdState(t, state)

	plan, err := Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   state,
		Op:      app.OpRun,
		Args:    []string{"claude", "--desktop", "custom"},
	})
	require.NoError(t, err)
	require.Equal(t, clientCommand, plan.Command)
	require.Equal(t, []string{node, "claude", "--desktop", "custom"}, plan.Args)
}
