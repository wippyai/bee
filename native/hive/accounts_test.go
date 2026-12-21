// SPDX-License-Identifier: MIT

package hive

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
	app "github.com/wippyai/runtime/cmd/app"
)

func TestValidateAccountName(t *testing.T) {
	for _, good := range []string{"a", "b", "c", "work", "personal-1", "team.alpha_2"} {
		require.NoError(t, ValidateAccountName(good), good)
	}
	for _, bad := range []string{"", "default", "Upper", "../escape", "a/b", ".hidden", "-dash", strings.Repeat("a", 33)} {
		require.Error(t, ValidateAccountName(bad), bad)
	}
}

func TestAccountSignedInDetectsStandardAndUnifiedTokens(t *testing.T) {
	root := t.TempDir()
	homeA, err := AccountHome(root, "agy", "a")
	require.NoError(t, err)
	homeC, err := AccountHome(root, "agy", "c")
	require.NoError(t, err)
	homeEmpty, err := AccountHome(root, "agy", "empty")
	require.NoError(t, err)

	require.NoError(t, os.MkdirAll(filepath.Join(homeA, ".gemini", "antigravity-cli"), 0o700))
	require.NoError(t, os.WriteFile(filepath.Join(homeA, ".gemini", "antigravity-cli", "antigravity-oauth-token"), []byte("x"), 0o600))

	require.NoError(t, os.MkdirAll(filepath.Join(homeC, ".gemini", "antigravity-cli"), 0o700))
	require.NoError(t, os.WriteFile(filepath.Join(homeC, ".gemini", "antigravity-cli", "antigravity-oauth-token-unified"), []byte("x"), 0o600))

	require.NoError(t, os.MkdirAll(filepath.Join(homeEmpty, ".gemini", "antigravity-cli"), 0o700))

	require.True(t, AccountSignedIn(homeA, "agy"))
	require.True(t, AccountSignedIn(homeC, "agy"))
	require.False(t, AccountSignedIn(homeEmpty, "agy"))

	items, err := ListAccountsWithUserHome(root, "", "agy")
	require.NoError(t, err)
	require.Equal(t, []AccountStatus{
		{Provider: "agy", Name: "a", SignedIn: true, Source: "bee"},
		{Provider: "agy", Name: "c", SignedIn: true, Source: "bee"},
		{Provider: "agy", Name: "empty", SignedIn: false, Source: "bee"},
	}, items)
}

func TestListAndResolveDiscoverExistingHostAgyProfilesWithoutReauth(t *testing.T) {
	root := t.TempDir()
	userHome := t.TempDir()
	require.NoError(t, os.MkdirAll(filepath.Join(userHome, ".gemini", "antigravity-cli"), 0o700))
	require.NoError(t, os.WriteFile(filepath.Join(userHome, ".gemini", "antigravity-cli", "antigravity-oauth-token"), []byte("a"), 0o600))
	require.NoError(t, os.MkdirAll(filepath.Join(userHome, ".agy-profiles", "b", ".gemini", "antigravity-cli"), 0o700))
	require.NoError(t, os.WriteFile(filepath.Join(userHome, ".agy-profiles", "b", ".gemini", "antigravity-cli", "antigravity-oauth-token"), []byte("b"), 0o600))
	require.NoError(t, os.MkdirAll(filepath.Join(userHome, ".agy-profiles", "c", ".gemini", "antigravity-cli"), 0o700))
	require.NoError(t, os.WriteFile(filepath.Join(userHome, ".agy-profiles", "c", ".gemini", "antigravity-cli", "antigravity-oauth-token-unified"), []byte("c"), 0o600))

	items, err := ListAccountsWithUserHome(root, userHome, "agy")
	require.NoError(t, err)
	require.Equal(t, []AccountStatus{
		{Provider: "agy", Name: "a", SignedIn: true, Source: "host:" + userHome},
		{Provider: "agy", Name: "b", SignedIn: true, Source: "host:" + filepath.Join(userHome, ".agy-profiles", "b")},
		{Provider: "agy", Name: "c", SignedIn: true, Source: "host:" + filepath.Join(userHome, ".agy-profiles", "c")},
	}, items)

	homeA, srcA, err := ResolveAgyAccountHome(root, userHome, "a")
	require.NoError(t, err)
	require.Equal(t, userHome, homeA)
	require.Equal(t, "host:"+userHome, srcA)

	homeC, srcC, err := ResolveAgyAccountHome(root, userHome, "c")
	require.NoError(t, err)
	require.Equal(t, filepath.Join(userHome, ".agy-profiles", "c"), homeC)
	require.Equal(t, "host:"+filepath.Join(userHome, ".agy-profiles", "c"), srcC)
}

func TestAccountLoginAndLogoutInvokeOfficialCLIInIsolatedHome(t *testing.T) {
	root := t.TempDir()
	fakeBin := t.TempDir()
	fakeAgy := filepath.Join(fakeBin, "agy")
	script := `#!/bin/sh
set -eu
mkdir -p "$HOME/.gemini/antigravity-cli"
case "$1" in
  login)
    printf '%s\n' "$*" > "$HOME/.gemini/antigravity-cli/antigravity-oauth-token-unified"
    ;;
  logout)
    rm -f "$HOME/.gemini/antigravity-cli/antigravity-oauth-token" "$HOME/.gemini/antigravity-cli/antigravity-oauth-token-unified"
    ;;
  *)
    exit 2
    ;;
esac
`
	require.NoError(t, os.WriteFile(fakeAgy, []byte(script), 0o755))
	t.Setenv("PATH", fakeBin+string(os.PathListSeparator)+os.Getenv("PATH"))

	var out, errBuf bytes.Buffer
	require.NoError(t, RunAccountCommand(context.Background(), root, []string{"login", "agy", "c", "--no-browser"}, strings.NewReader(""), &out, &errBuf))
	require.Contains(t, out.String(), "Account agy/c ready")

	homeC, err := AccountHome(root, "agy", "c")
	require.NoError(t, err)
	info, err := os.Stat(homeC)
	require.NoError(t, err)
	require.Equal(t, os.FileMode(0o700), info.Mode().Perm())
	require.True(t, AccountSignedIn(homeC, "agy"))

	out.Reset()
	require.NoError(t, RunAccountCommand(context.Background(), root, []string{"list", "agy"}, strings.NewReader(""), &out, &errBuf))
	require.Contains(t, out.String(), "agy\tc\tsigned in")

	require.NoError(t, RunAccountCommand(context.Background(), root, []string{"logout", "agy", "c"}, strings.NewReader(""), &out, &errBuf))
	require.False(t, AccountSignedIn(homeC, "agy"))
}

func TestPlanDispatchesAccountCommandWithoutBootingNode(t *testing.T) {
	_ = isolatedConfig(t)
	plan, err := Component().Plan(context.Background(), app.Launch{
		Command: "bee",
		State:   t.TempDir(),
		Op:      app.OpRun,
		Args:    []string{"account", "list"},
	})
	require.NoError(t, err)
	require.NotNil(t, plan.Run)
	require.Nil(t, plan.Prepare)
}
