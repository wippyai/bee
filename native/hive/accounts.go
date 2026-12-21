// SPDX-License-Identifier: MIT

package hive

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

const (
	accountsRootEnv = "BEE_ACCOUNTS_ROOT"
	userHomeEnv     = "BEE_USER_HOME"
	accountsDirName = "accounts"
)

var validAccountName = regexp.MustCompile(`^[a-z0-9][a-z0-9._-]{0,31}$`)

type accountProvider struct {
	executable string
	loginArgs  func(noBrowser bool) []string
	logoutArgs []string
	tokenPaths []string
}

var accountProviders = map[string]accountProvider{
	"agy": {
		executable: "agy",
		loginArgs: func(noBrowser bool) []string {
			if noBrowser {
				return []string{"login", "--no-browser"}
			}
			return []string{"login"}
		},
		logoutArgs: []string{"logout"},
		tokenPaths: []string{
			filepath.Join(".gemini", "antigravity-cli", "antigravity-oauth-token"),
			filepath.Join(".gemini", "antigravity-cli", "antigravity-oauth-token-unified"),
		},
	},
}

// RealUserHome returns the OS user's real home directory (from BEE_USER_HOME,
// /etc/passwd via os/user, or HOME fallback), so existing ~/.agy-profiles/*
// and ~/.gemini/antigravity-cli are found even when invoked from an agyp shell.
func RealUserHome() string {
	if override := strings.TrimSpace(os.Getenv(userHomeEnv)); override != "" && filepath.IsAbs(override) {
		return filepath.Clean(override)
	}
	if u, err := user.Current(); err == nil && u != nil && filepath.IsAbs(u.HomeDir) {
		return filepath.Clean(u.HomeDir)
	}
	if home, err := os.UserHomeDir(); err == nil && filepath.IsAbs(home) {
		return filepath.Clean(home)
	}
	return ""
}

// AccountsDir returns the machine-level directory holding isolated official
// provider account homes. When BEE_ACCOUNTS_ROOT is set, that absolute path is
// used; otherwise it lives beside the machine's hive under os.UserConfigDir().
func AccountsDir() (string, error) {
	if override := strings.TrimSpace(os.Getenv(accountsRootEnv)); override != "" {
		if !filepath.IsAbs(override) {
			return "", fmt.Errorf("bee account: %s must be an absolute path", accountsRootEnv)
		}
		return filepath.Clean(override), nil
	}
	config, err := os.UserConfigDir()
	if err != nil {
		return "", fmt.Errorf("bee account: locate user configuration directory: %w", err)
	}
	return filepath.Join(config, "bee", accountsDirName), nil
}

// ValidateAccountName checks that name is a safe single-segment account label.
func ValidateAccountName(name string) error {
	if name == "default" {
		return errors.New(`account name "default" is reserved for the machine login`)
	}
	if !validAccountName.MatchString(name) {
		return fmt.Errorf("invalid account name %q: use 1-32 lowercase letters, digits, '.', '_' or '-'", name)
	}
	return nil
}

// AccountHome returns the Bee-managed isolated HOME directory for (provider, name).
func AccountHome(root, provider, name string) (string, error) {
	if _, ok := accountProviders[provider]; !ok {
		return "", fmt.Errorf("unsupported account provider %q (supported: agy)", provider)
	}
	if err := ValidateAccountName(name); err != nil {
		return "", err
	}
	return filepath.Join(root, provider, name), nil
}

// AccountStatus summarizes one configured account without reading token bytes.
type AccountStatus struct {
	Provider string
	Name     string
	SignedIn bool
	Source   string // "bee" or "host:<path>"
}

// AccountSignedIn checks whether any official login token file exists for the
// account. It checks file metadata only and never reads token bytes.
func AccountSignedIn(home, provider string) bool {
	spec, ok := accountProviders[provider]
	if !ok {
		return false
	}
	for _, rel := range spec.tokenPaths {
		info, err := os.Stat(filepath.Join(home, rel))
		if err == nil && !info.IsDir() {
			return true
		}
	}
	return false
}

// ResolveAgyAccountHome returns the existing official account home for name,
// preferring an already signed-in Bee account, then an existing ~/.agy-profiles/<name>
// profile, and finally the user's real ~/.gemini/antigravity-cli for "a".
func ResolveAgyAccountHome(root, userHome, name string) (home string, source string, err error) {
	beeHome, err := AccountHome(root, "agy", name)
	if err != nil {
		return "", "", err
	}
	if AccountSignedIn(beeHome, "agy") {
		return beeHome, "bee", nil
	}
	if userHome != "" {
		profileHome := filepath.Join(userHome, ".agy-profiles", name)
		if info, statErr := os.Stat(filepath.Join(profileHome, ".gemini", "antigravity-cli")); statErr == nil && info.IsDir() {
			return profileHome, "host:" + profileHome, nil
		}
		if name == "a" {
			if info, statErr := os.Stat(filepath.Join(userHome, ".gemini", "antigravity-cli")); statErr == nil && info.IsDir() {
				return userHome, "host:" + userHome, nil
			}
		}
	}
	return beeHome, "bee", nil
}

// ListAccounts returns configured accounts for provider (or all supported
// providers when provider is empty), including existing host ~/.agy-profiles/*
// and ~/.gemini/antigravity-cli ("a") accounts so users never need to re-auth.
func ListAccounts(root, provider string) ([]AccountStatus, error) {
	return ListAccountsWithUserHome(root, RealUserHome(), provider)
}

// ListAccountsWithUserHome lists Bee-managed and existing host accounts under userHome.
func ListAccountsWithUserHome(root, userHome, provider string) ([]AccountStatus, error) {
	var providers []string
	if provider != "" {
		if _, ok := accountProviders[provider]; !ok {
			return nil, fmt.Errorf("unsupported account provider %q (supported: agy)", provider)
		}
		providers = []string{provider}
	} else {
		for p := range accountProviders {
			providers = append(providers, p)
		}
		sort.Strings(providers)
	}
	var out []AccountStatus
	for _, p := range providers {
		byName := map[string]AccountStatus{}
		if p == "agy" && userHome != "" {
			if AccountSignedIn(userHome, "agy") {
				byName["a"] = AccountStatus{Provider: "agy", Name: "a", SignedIn: true, Source: "host:" + userHome}
			}
			if entries, err := os.ReadDir(filepath.Join(userHome, ".agy-profiles")); err == nil {
				for _, entry := range entries {
					if !entry.IsDir() || ValidateAccountName(entry.Name()) != nil {
						continue
					}
					home := filepath.Join(userHome, ".agy-profiles", entry.Name())
					if info, statErr := os.Stat(filepath.Join(home, ".gemini", "antigravity-cli")); statErr == nil && info.IsDir() {
						byName[entry.Name()] = AccountStatus{
							Provider: "agy",
							Name:     entry.Name(),
							SignedIn: AccountSignedIn(home, "agy"),
							Source:   "host:" + home,
						}
					}
				}
			}
		}
		if entries, err := os.ReadDir(filepath.Join(root, p)); err == nil {
			for _, entry := range entries {
				if !entry.IsDir() || ValidateAccountName(entry.Name()) != nil {
					continue
				}
				home := filepath.Join(root, p, entry.Name())
				signedIn := AccountSignedIn(home, p)
				if existing, exists := byName[entry.Name()]; !exists || signedIn || !existing.SignedIn {
					byName[entry.Name()] = AccountStatus{
						Provider: p,
						Name:     entry.Name(),
						SignedIn: signedIn,
						Source:   "bee",
					}
				}
			}
		} else if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		for _, status := range byName {
			out = append(out, status)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].Provider != out[j].Provider {
			return out[i].Provider < out[j].Provider
		}
		return out[i].Name < out[j].Name
	})
	return out, nil
}

func accountCommandEnv(home string) []string {
	env := os.Environ()
	out := make([]string, 0, len(env)+1)
	for _, entry := range env {
		if strings.HasPrefix(entry, "HOME=") {
			continue
		}
		out = append(out, entry)
	}
	return append(out, "HOME="+home)
}

func runProviderAuth(ctx context.Context, home, executable string, args []string, stdin io.Reader, stdout, stderr io.Writer) error {
	if err := os.MkdirAll(home, 0o700); err != nil {
		return fmt.Errorf("create account home: %w", err)
	}
	if err := os.Chmod(home, 0o700); err != nil {
		return fmt.Errorf("secure account home: %w", err)
	}
	bin, err := exec.LookPath(executable)
	if err != nil {
		return fmt.Errorf("%s not found in PATH: %w", executable, err)
	}
	cmd := exec.CommandContext(ctx, bin, args...)
	cmd.Env = accountCommandEnv(home)
	cmd.Stdin = stdin
	cmd.Stdout = stdout
	cmd.Stderr = stderr
	return cmd.Run()
}

// RunAccountCommand handles `bee account <login|list|logout> ...`.
func RunAccountCommand(ctx context.Context, root string, args []string, stdin io.Reader, stdout, stderr io.Writer) error {
	if len(args) == 0 {
		return errors.New("bee account: usage: bee account login agy NAME [--no-browser] | bee account list [agy] | bee account logout agy NAME")
	}
	switch args[0] {
	case "list":
		if len(args) > 2 {
			return errors.New("bee account list: expected optional provider name (e.g. bee account list agy)")
		}
		provider := ""
		if len(args) == 2 {
			provider = args[1]
		}
		items, err := ListAccounts(root, provider)
		if err != nil {
			return err
		}
		if len(items) == 0 {
			_, _ = fmt.Fprintln(stdout, "No Bee accounts configured. Sign in with: bee account login agy NAME")
			return nil
		}
		for _, item := range items {
			state := "not signed in"
			if item.SignedIn {
				state = "signed in"
			}
			_, _ = fmt.Fprintf(stdout, "%s\t%s\t%s\t(%s)\n", item.Provider, item.Name, state, item.Source)
		}
		return nil

	case "login":
		if len(args) < 3 || len(args) > 4 {
			return errors.New("bee account login: usage: bee account login agy NAME [--no-browser]")
		}
		provider, name := args[1], args[2]
		noBrowser := false
		if len(args) == 4 {
			if args[3] != "--no-browser" {
				return fmt.Errorf("bee account login: unknown flag %q (supported: --no-browser)", args[3])
			}
			noBrowser = true
		}
		home, err := AccountHome(root, provider, name)
		if err != nil {
			return err
		}
		spec := accountProviders[provider]
		if err := os.MkdirAll(filepath.Dir(home), 0o700); err != nil {
			return fmt.Errorf("create provider accounts directory: %w", err)
		}
		if err := runProviderAuth(ctx, home, spec.executable, spec.loginArgs(noBrowser), stdin, stdout, stderr); err != nil {
			return err
		}
		_, _ = fmt.Fprintf(stdout, "Account %s/%s ready in %s\n", provider, name, home)
		return nil

	case "logout":
		if len(args) != 3 {
			return errors.New("bee account logout: usage: bee account logout agy NAME")
		}
		provider, name := args[1], args[2]
		home, err := AccountHome(root, provider, name)
		if err != nil {
			return err
		}
		if _, err := os.Stat(home); errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("bee account logout: Bee-managed account %s/%s does not exist", provider, name)
		}
		spec := accountProviders[provider]
		return runProviderAuth(ctx, home, spec.executable, spec.logoutArgs, stdin, stdout, stderr)

	default:
		return fmt.Errorf("bee account: unknown command %q; available: login, list, logout", args[0])
	}
}
