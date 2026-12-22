// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/fsnotify/fsnotify"
	"github.com/stretchr/testify/require"
	clusterapi "github.com/wippyai/runtime/api/cluster"
	app "github.com/wippyai/runtime/cmd/app"
)

func TestOnlyNetworkChangesRestartABee(t *testing.T) {
	applied := &Hive{Secret: "a", Advertise: "", Seeds: nil}
	require.False(t, networkChanged(applied, nil))
	require.False(t, networkChanged(applied, &Hive{Secret: "a", Machine: "m", Port: 31000}), "a machine name or port changes nothing running")
	require.False(t, networkChanged(applied, &Hive{Secret: "a", Seeds: []string{"192.0.2.1:31000"}}), "a new seed is not needed by a running bee")
	require.True(t, networkChanged(applied, &Hive{Secret: "b"}), "a hive with another secret")
	require.True(t, networkChanged(applied, &Hive{Secret: "a", Advertise: "192.0.2.1"}), "a machine that became reachable")
	require.True(t, networkChanged(nil, &Hive{Secret: "a"}), "a bee that started outside any hive")
}

func TestARunningBeeStopsAndRelaunchesWhenItsMachineJoinsAHive(t *testing.T) {
	dir := isolatedConfig(t)
	interrupted := make(chan struct{}, 1)
	watch := &hiveWatch{dir: dir, applied: nil, interrupt: func() { interrupted <- struct{}{} }}
	host := &Host{watch: watch}
	var relaunched atomic.Int32
	host.relaunch = func() error { relaunched.Add(1); return nil }
	require.NoError(t, watch.start())
	defer watch.close()

	require.NoError(t, host.finish())
	require.Zero(t, relaunched.Load(), "a bee that is not asked to restart ends")

	_, err := Ensure(dir)
	require.NoError(t, err)
	select {
	case <-interrupted:
	case <-time.After(5 * time.Second):
		t.Fatal("the bee did not stop for the hive it was not started in")
	}
	require.NoError(t, host.finish())
	require.Equal(t, int32(1), relaunched.Load())
}

func TestARunningBeeKeepsRunningWhenOnlySeedsChange(t *testing.T) {
	dir := isolatedConfig(t)
	hive, err := Ensure(dir)
	require.NoError(t, err)
	interrupted := make(chan struct{}, 1)
	watch := &hiveWatch{dir: dir, applied: hive, interrupt: func() { interrupted <- struct{}{} }}
	require.NoError(t, watch.start())
	defer watch.close()
	changed := *hive
	changed.Seeds = []string{"192.0.2.1:31000"}
	require.NoError(t, WriteHive(dir, changed))
	select {
	case <-interrupted:
		t.Fatal("a seed change stopped the bee")
	case <-time.After(300 * time.Millisecond):
	}
}

func TestRemoteNodesAreRememberedAsSeedsForLaterStarts(t *testing.T) {
	dir := isolatedConfig(t)
	hive, err := Ensure(dir)
	require.NoError(t, err)
	require.NoError(t, writeFile(filepath.Join(dir, nodesDir, "bee-00000000000000000000000000000001"+keySuffix), []byte("key")))

	for node, address := range map[string]string{"bee-00000000000000000000000000000001": "192.0.2.1:31000", "bee-00000000000000000000000000000002": "192.0.2.9:32000", "793c2287-0ef9-5880-89ae-881bade4c960": "192.0.2.9:32003", "bee-client-00000000000000000000000000000003": "192.0.2.9:32001", "stranger": "192.0.2.9:32002", "bee-remote": "192.0.2.9:32004"} {
		require.NoError(t, rememberRemote(dir, clusterapi.NodeInfo{ID: clusterapi.NodeID(node), Addr: address}))
	}
	require.ElementsMatch(t, []string{"192.0.2.9:32000", "192.0.2.9:32003"}, remoteAddresses(dir), "only nodes of other machines are remembered, including one under an adopted id")

	config, _, err := Prepare(dir, t.TempDir(), hive, &Members{})
	require.NoError(t, err)
	require.Contains(t, config.Sub("cluster").GetString("membership.join_addrs", ""), "192.0.2.9:32000")
}

func TestRememberedAddressesAreBounded(t *testing.T) {
	dir := isolatedConfig(t)
	for index := 0; index < maxRemote+5; index++ {
		require.NoError(t, rememberRemote(dir, clusterapi.NodeInfo{ID: clusterapi.NodeID(fmt.Sprintf("bee-%032x", index)), Addr: "192.0.2.9:" + strconv.Itoa(32000+index)}))
		old := time.Now().Add(time.Duration(index-100) * time.Second)
		require.NoError(t, os.Chtimes(filepath.Join(dir, remoteDir, fmt.Sprintf("bee-%032x", index)+addressSuffix), old, old))
	}
	require.NoError(t, pruneRemote(dir))
	require.Len(t, remoteAddresses(dir), maxRemote)
	require.NotContains(t, remoteAddresses(dir), "192.0.2.9:32000", "the oldest address goes first")
}

func TestABeeRestartsAsTheSameCommandWhenItStopsForAJoinedHive(t *testing.T) {
	dir := isolatedConfig(t)
	host := Component()
	plan, err := host.Plan(context.Background(), app.Launch{Command: "bee", State: t.TempDir(), Op: app.OpRun})
	require.NoError(t, err)
	_, release, err := plan.Prepare(context.Background())
	require.NoError(t, err)
	var relaunched atomic.Int32
	host.relaunch = func() error { relaunched.Add(1); return nil }
	host.watch.interrupt = func() {}
	require.NoError(t, host.Start(context.Background()))
	_, err = Ensure(dir)
	require.NoError(t, err)
	require.Eventually(t, host.watch.restartRequested, 5*time.Second, 10*time.Millisecond)
	require.NoError(t, host.Stop(context.Background()))
	require.NoError(t, release())
	require.Equal(t, int32(1), relaunched.Load())
}

func TestARunningBeeReportsARenamedMachineWithoutRestarting(t *testing.T) {
	dir := isolatedConfig(t)
	hive, err := Ensure(dir)
	require.NoError(t, err)
	interrupted := make(chan struct{}, 1)
	renamed := make(chan string, 4)
	watch := &hiveWatch{dir: dir, applied: hive, interrupt: func() { interrupted <- struct{}{} },
		renamed: func(current *Hive) { renamed <- current.Name }}
	require.NoError(t, watch.start())
	defer watch.close()
	require.NoError(t, Rename(dir, "studio", nil))
	select {
	case name := <-renamed:
		require.Equal(t, "studio", name)
	case <-time.After(5 * time.Second):
		t.Fatal("the rename was not reported")
	}
	select {
	case <-interrupted:
		t.Fatal("a rename stopped the bee")
	case <-time.After(200 * time.Millisecond):
	}
}

type metaMembership struct {
	fakeMembership
	updates chan map[string]string
}

func (m metaMembership) UpdateMeta(updates map[string]string) { m.updates <- updates }

func TestMembersAdvertiseTheMachineNameInGossip(t *testing.T) {
	members := &Members{}
	updates := make(chan map[string]string, 1)
	members.bind(metaMembership{updates: updates})
	members.advertise(&Hive{Machine: "m1", Name: "studio"})
	require.Equal(t, map[string]string{MetaMachine: "m1", MetaMachineName: "studio"}, <-updates)
	members.advertise(nil)
	require.Empty(t, updates, "a machine without a hive advertises nothing")
}

func TestAClientAdvertisesItsRoleInGossip(t *testing.T) {
	members := &Members{client: true}
	updates := make(chan map[string]string, 1)
	members.bind(metaMembership{updates: updates})
	members.advertise(&Hive{Machine: "m1", Name: "studio"})
	require.Equal(t, map[string]string{MetaMachine: "m1", MetaMachineName: "studio", MetaRole: ClientRole}, <-updates)
}

func TestTheWatchReportsARenameThatKeepsTheFileSizeAndTime(t *testing.T) {
	dir := isolatedConfig(t)
	_, err := Ensure(dir)
	require.NoError(t, err)
	require.NoError(t, Rename(dir, "aaaaaa", nil))
	hive, err := ReadHive(dir)
	require.NoError(t, err)
	path := filepath.Join(dir, hiveFile)
	before, err := os.Stat(path)
	require.NoError(t, err)
	renamed := make(chan string, 4)
	watch := &hiveWatch{dir: dir, applied: hive, interrupt: func() {},
		renamed: func(current *Hive) { renamed <- current.Name }}
	events := make(chan fsnotify.Event)
	ctx, cancel := context.WithCancel(context.Background())
	stopped := make(chan struct{})
	go func() { watch.run(ctx, events); close(stopped) }()
	defer func() { cancel(); <-stopped }()
	events <- fsnotify.Event{Name: "other"}
	require.NoError(t, Rename(dir, "bbbbbb", nil))
	require.NoError(t, os.Chtimes(path, before.ModTime(), before.ModTime()))
	after, err := os.Stat(path)
	require.NoError(t, err)
	require.Equal(t, before.Size(), after.Size())
	events <- fsnotify.Event{Name: path, Op: fsnotify.Write}
	events <- fsnotify.Event{Name: "other"}
	require.Len(t, renamed, 1, "the rename was not reported")
	require.Equal(t, "bbbbbb", <-renamed)
}

func TestTheWatchReportsARenameMadeBeforeItFirstReadsTheFile(t *testing.T) {
	dir := isolatedConfig(t)
	hive, err := Ensure(dir)
	require.NoError(t, err)
	require.NoError(t, Rename(dir, "studio", nil))
	renamed := make(chan string, 4)
	watch := &hiveWatch{dir: dir, applied: hive, interrupt: func() {},
		renamed: func(current *Hive) { renamed <- current.Name }}
	events := make(chan fsnotify.Event)
	ctx, cancel := context.WithCancel(context.Background())
	stopped := make(chan struct{})
	go func() { watch.run(ctx, events); close(stopped) }()
	defer func() { cancel(); <-stopped }()
	events <- fsnotify.Event{Name: "other"}
	require.Len(t, renamed, 1, "a rename made before the watch read the file was not reported")
	require.Equal(t, "studio", <-renamed)
}

func TestHiveWatchFallsBackToPollingWhenWatcherCannotStart(t *testing.T) {
	dir := isolatedConfig(t)
	failWatcher := func() (*fsnotify.Watcher, error) {
		return nil, errors.New("couldn't initialize inotify: too many open files")
	}

	// Verify join-triggered restart works under polling fallback.
	interrupted := make(chan struct{}, 1)
	watch := &hiveWatch{
		dir:          dir,
		applied:      nil,
		interrupt:    func() { interrupted <- struct{}{} },
		newWatcher:   failWatcher,
		pollInterval: 10 * time.Millisecond,
	}
	require.NoError(t, watch.start())
	defer watch.close()

	hive, err := Ensure(dir)
	require.NoError(t, err)
	select {
	case <-interrupted:
	case <-time.After(2 * time.Second):
		t.Fatal("polling fallback did not detect hive init")
	}
	require.True(t, watch.restartRequested())

	// Verify rename notification without restart works under polling fallback.
	renamed := make(chan string, 4)
	renameWatch := &hiveWatch{
		dir:          dir,
		applied:      hive,
		interrupt:    func() { t.Error("rename should not interrupt") },
		renamed:      func(current *Hive) { renamed <- current.Name },
		newWatcher:   failWatcher,
		pollInterval: 10 * time.Millisecond,
	}
	require.NoError(t, renameWatch.start())
	defer renameWatch.close()

	require.NoError(t, Rename(dir, "studio-poll", nil))
	select {
	case name := <-renamed:
		require.Equal(t, "studio-poll", name)
	case <-time.After(2 * time.Second):
		t.Fatal("polling fallback did not detect machine rename")
	}
}
