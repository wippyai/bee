// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestUniqueNameKeepsAFreeNameAndSuffixesATakenOne(t *testing.T) {
	require.Equal(t, "work", uniqueName("work", nil))
	require.Equal(t, "work-2", uniqueName("work", map[string]string{"a": "work"}))
	require.Equal(t, "work-3", uniqueName("work", map[string]string{"a": "work", "b": "Work-2"}), "names differ regardless of case")
}

func TestHostNameIsAValidName(t *testing.T) {
	require.True(t, ValidName(hostName()))
	require.Equal(t, "laptop", shortHostName("Laptop.local"))
	require.Equal(t, "machine", shortHostName(""))
}

func TestValidNameBoundsTheName(t *testing.T) {
	require.True(t, ValidName("fed-2"))
	require.True(t, ValidName("Mac mini"))
	require.False(t, ValidName(""))
	require.False(t, ValidName(" padded "))
	require.False(t, ValidName("two\nlines"))
	require.False(t, ValidName(strings.Repeat("a", maxNameRunes+1)))
}

func TestEnsureNamesTheMachineByItsHostnameOnce(t *testing.T) {
	dir := t.TempDir()
	created, err := Ensure(dir)
	require.NoError(t, err)
	require.Equal(t, hostName(), created.Name)
	created.Name = "kept"
	require.NoError(t, WriteHive(dir, *created))
	again, err := Ensure(dir)
	require.NoError(t, err)
	require.Equal(t, "kept", again.Name)
}

func TestRenameWritesTheNameAndRefusesATakenOne(t *testing.T) {
	dir := t.TempDir()
	hive, err := Ensure(dir)
	require.NoError(t, err)
	hive.Machines = map[string]string{"other": "studio"}
	require.NoError(t, WriteHive(dir, *hive))

	require.NoError(t, Rename(dir, "desk", nil))
	read, err := ReadHive(dir)
	require.NoError(t, err)
	require.Equal(t, "desk", read.Name)
	require.Equal(t, "studio", read.Machines["other"])

	require.NoError(t, Rename(dir, "desk", nil))
	require.ErrorContains(t, Rename(dir, "Studio", nil), "already names another machine")
	require.ErrorContains(t, Rename(dir, "Lab", []string{"lab"}), "already names another machine", "a name the live hive reports is taken too")
	require.ErrorContains(t, Rename(dir, " ", nil), "name")
	require.NoError(t, Rename(dir, "desk", nil), "a machine keeps its own name")
}

func TestRenameNeedsAHive(t *testing.T) {
	require.ErrorContains(t, Rename(t.TempDir(), "desk", nil), "bee hive init")
}

func TestJoinNamesTheMachinesOfOneHiveApart(t *testing.T) {
	hasRoutableInterface(t)
	inviter, joiner := t.TempDir(), t.TempDir()
	first, err := Ensure(inviter)
	require.NoError(t, err)
	first.Name = "work"
	require.NoError(t, WriteHive(inviter, *first))
	second, err := Ensure(joiner)
	require.NoError(t, err)
	second.Name = "work"
	require.NoError(t, WriteHive(joiner, *second))

	out, notes := &lockedBuffer{}, &lockedBuffer{}
	done := make(chan error, 1)
	go func() { done <- invitation(context.Background(), inviter, 3*time.Second, out, notes) }()
	require.Eventually(t, func() bool { return strings.Contains(out.String(), "\n") }, 5*time.Second, 10*time.Millisecond)
	var joined lockedBuffer
	require.NoError(t, Join(context.Background(), joiner, strings.TrimSpace(out.String()), &joined))
	require.NoError(t, <-done)

	left, err := ReadHive(inviter)
	require.NoError(t, err)
	right, err := ReadHive(joiner)
	require.NoError(t, err)
	require.Equal(t, "work", left.Name)
	require.Equal(t, "work-2", right.Name, "the hive names the joiner apart from its own machines")
	require.Equal(t, map[string]string{right.Machine: "work-2"}, left.Machines)
	require.Equal(t, map[string]string{left.Machine: "work"}, right.Machines)
	require.Contains(t, joined.String(), "work-2")
}
