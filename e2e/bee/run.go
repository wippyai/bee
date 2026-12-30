// Package bee runs the product under test: a given Bee binary in an isolated
// run directory, with stub agent CLIs on PATH.
package bee

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// agentCLIs are the executables of the drivers Bee ships. A run resolves each
// to a stub or to nothing.
var agentCLIs = []string{"agy", "claude", "codex", "grok", "muse", "opencode", "pi"}

// systemPath follows the stubs on the PATH of a run.
const systemPath = "/usr/bin:/bin"

// Run is one isolated environment: a home, a project folder, stubs and the
// artifacts recorded about them.
type Run struct {
	Binary    string
	Name      string
	ID        string
	Dir       string
	Home      string
	Project   string
	BinDir    string
	Artifacts string

	displays []*Display
	nodes    []*Node
	pairings []*Pairing
	clients  []*Client
	Record   *Recorder
	// Extra are variables every process of the run has besides its own.
	Extra []string
}

// ModuleDir is the e2e module directory.
func ModuleDir() string {
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		panic("bee: no source position for the module directory")
	}
	return filepath.Dir(filepath.Dir(file))
}

// Fixtures is the repository's fixture directory.
func Fixtures() string { return filepath.Join(ModuleDir(), "..", "tests", "fixtures") }

// Binary returns the absolute path of the Bee binary BEE names.
func Binary() (string, error) {
	path := os.Getenv("BEE")
	if path == "" {
		return "", errors.New("set BEE to the Bee binary under test")
	}
	return resolveBinary(path)
}

func resolveBinary(path string) (string, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(abs)
	if err != nil {
		return "", err
	}
	if info.IsDir() || info.Mode()&0o111 == 0 {
		return "", fmt.Errorf("%s is not an executable file", abs)
	}
	return abs, nil
}

// NewRun creates a run directory named after name under parent, or under the
// module's .runs when parent is empty.
func NewRun(parent, name, binary string) (*Run, error) {
	binary, err := resolveBinary(binary)
	if err != nil {
		return nil, err
	}
	if parent == "" {
		parent = runsDir()
	}
	parent, err = filepath.Abs(parent)
	if err != nil {
		return nil, err
	}
	var random [3]byte
	if _, err := rand.Read(random[:]); err != nil {
		return nil, err
	}
	id := time.Now().Format("0102-150405") + "-" + hex.EncodeToString(random[:])
	dir := filepath.Join(parent, name, id)
	r := &Run{Binary: binary, Name: name, ID: id, Dir: dir,
		Home: filepath.Join(dir, "home"), Project: filepath.Join(dir, "project"),
		BinDir: filepath.Join(dir, "bin"), Artifacts: filepath.Join(dir, "artifacts")}
	for _, d := range []string{r.Home, r.Project, r.BinDir, r.Artifacts, r.path("tmp")} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			return nil, err
		}
	}
	if err := os.MkdirAll(r.path("rt"), 0o700); err != nil {
		return nil, err
	}
	if err := r.installShellFiles(); err != nil {
		return nil, err
	}
	if err := r.installStubs(); err != nil {
		return nil, err
	}
	if err := r.checkCLIs(); err != nil {
		return nil, err
	}
	gitconfig := "[user]\n\tname = e2e\n\temail = e2e.invalid\n[init]\n\tdefaultBranch = main\n"
	if err := os.WriteFile(r.path("gitconfig"), []byte(gitconfig), 0o644); err != nil {
		return nil, err
	}
	if err := r.Git(r.Project, "init", "--quiet"); err != nil {
		return nil, err
	}
	r.Record = newRecorder(r.Artifacts, name, binary)
	return r, nil
}

func (r *Run) path(name string) string { return filepath.Join(r.Dir, name) }

// Env is the whole environment of every process of the run.
func (r *Run) Env() []string {
	return append([]string{
		"HOME=" + r.Home,
		"XDG_CONFIG_HOME=" + filepath.Join(r.Home, ".config"),
		"XDG_CACHE_HOME=" + filepath.Join(r.Home, ".cache"),
		"XDG_DATA_HOME=" + filepath.Join(r.Home, ".local", "share"),
		"XDG_STATE_HOME=" + filepath.Join(r.Home, ".local", "state"),
		"XDG_RUNTIME_DIR=" + r.path("rt"),
		"TMPDIR=" + r.path("tmp"),
		"GIT_CONFIG_GLOBAL=" + r.path("gitconfig"),
		"GIT_CONFIG_SYSTEM=/dev/null",
		"PATH=" + r.BinDir + ":" + systemPath,
		"SHELL=/bin/sh",
		"USER=e2e",
		"LOGNAME=e2e",
		"TERM=xterm-256color",
		"COLORTERM=truecolor",
		"LANG=C.UTF-8",
		"LC_ALL=C.UTF-8",
		"BEE_E2E_RUN=" + r.ID,
	}, r.Extra...)
}

// UseCLI puts the program at path on the PATH of the run under name, in place
// of its stub.
func (r *Run) UseCLI(name, path string) error {
	link := filepath.Join(r.BinDir, name)
	if err := os.Remove(link); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return os.Symlink(path, link)
}

// Folder creates another project folder of the run, with its repository.
func (r *Run) Folder(name string) (string, error) {
	folder := r.path(name)
	if err := os.MkdirAll(folder, 0o755); err != nil {
		return "", err
	}
	return folder, r.Git(folder, "init", "--quiet")
}

// Git runs git in dir within the run's environment.
func (r *Run) Git(dir string, args ...string) error {
	cmd := exec.Command("git", args...)
	cmd.Dir, cmd.Env = dir, r.Env()
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("git %s: %w: %s", strings.Join(args, " "), err, out)
	}
	return nil
}

// installShellFiles gives the shells of the run one plain prompt, which names
// no user or host.
func (r *Run) installShellFiles() error {
	for name, content := range map[string]string{
		".bashrc":                   "PS1='" + ui.ShellPrompt + " '\n",
		".profile":                  "PS1='" + ui.ShellPrompt + " '\n",
		".sudo_as_admin_successful": "",
	} {
		if err := os.WriteFile(filepath.Join(r.Home, name), []byte(content), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func shellWord(s string) string { return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'" }

// installStubs writes one launcher per stub CLI, each re-entering this
// executable in stub mode.
func (r *Run) installStubs() error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	fixtures, err := filepath.Abs(Fixtures())
	if err != nil {
		return err
	}
	for _, name := range stub.Names {
		script := fmt.Sprintf("#!/bin/sh\nexec %s %s %s %s \"$@\"\n", shellWord(self), stub.Flag, name, shellWord(fixtures))
		if err := os.WriteFile(filepath.Join(r.BinDir, name), []byte(script), 0o755); err != nil {
			return err
		}
	}
	return nil
}

// Resolve finds name on the PATH of the run.
func (r *Run) Resolve(name string) (string, bool) {
	for _, dir := range append([]string{r.BinDir}, filepath.SplitList(systemPath)...) {
		path := filepath.Join(dir, name)
		if info, err := os.Stat(path); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return path, true
		}
	}
	return "", false
}

// checkCLIs refuses a run in which an agent CLI resolves to anything but a stub.
func (r *Run) checkCLIs() error {
	for _, name := range agentCLIs {
		path, found := r.Resolve(name)
		if found != slices.Contains(stub.Names, name) || (found && filepath.Dir(path) != r.BinDir) {
			if found {
				return fmt.Errorf("agent CLI %s resolves to %s, outside the stubs in %s", name, path, r.BinDir)
			}
			return fmt.Errorf("stub CLI %s is missing", name)
		}
	}
	return nil
}

// Login writes placeholder login files, which the drivers take as evidence of
// an account.
func (r *Run) Login() error {
	for path, content := range map[string]string{
		".claude/.credentials.json":                       "{}\n",
		".codex/auth.json":                                "{}\n",
		".gemini/antigravity-cli/antigravity-oauth-token": "fixture\n",
	} {
		full := filepath.Join(r.Home, path)
		if err := os.MkdirAll(filepath.Dir(full), 0o700); err != nil {
			return err
		}
		if err := os.WriteFile(full, []byte(content), 0o600); err != nil {
			return err
		}
	}
	return nil
}

// Close stops every display and node of the run, checks that no process of it
// remains and collects the logs.
func (r *Run) Close(ctx context.Context) error {
	var errs []error
	for _, c := range r.clients {
		c.Close()
	}
	for _, p := range r.pairings {
		p.stop()
	}
	for _, d := range r.displays {
		errs = append(errs, d.Close(ctx))
	}
	for _, n := range r.nodes {
		errs = append(errs, n.Stop(ctx))
	}
	left, err := r.Leftovers(ctx)
	errs = append(errs, err)
	if len(left) > 0 {
		errs = append(errs, fmt.Errorf("processes left behind: %s", Describe(left)))
		kill(left)
	}
	errs = append(errs, r.Collect(), r.Record.Finish(), r.checkArtifacts())
	return errors.Join(errs...)
}

// checkArtifacts refuses recorded text that names the host's home directory.
func (r *Run) checkArtifacts() error {
	if !isolated() {
		return nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	return filepath.WalkDir(r.Artifacts, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || strings.HasSuffix(path, ".png") {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, private := range []string{home + "/", os.Getenv(hostNameEnv)} {
			if private != "" && strings.Contains(string(data), private) {
				return fmt.Errorf("artifact %s names the host's home directory or machine", HostPath(path))
			}
		}
		return nil
	})
}

// Collect copies Bee's logs and diagnostics into the artifacts, redacted.
func (r *Run) Collect() error {
	var errs []error
	for _, root := range []string{filepath.Join(r.Project, ".bee"), r.path("logs")} {
		err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
			if err != nil {
				return err
			}
			rel, err := filepath.Rel(r.Dir, path)
			if err != nil {
				return err
			}
			log := strings.HasSuffix(path, ".log") || strings.HasSuffix(path, ".jsonl") || strings.Contains(rel, "diagnostics"+string(filepath.Separator))
			if entry.IsDir() || !entry.Type().IsRegular() || !log {
				return nil
			}
			data, err := os.ReadFile(path)
			if err != nil {
				return err
			}
			to := filepath.Join(r.Artifacts, "logs", strings.ReplaceAll(rel, string(filepath.Separator), "_"))
			if err := os.MkdirAll(filepath.Dir(to), 0o755); err != nil {
				return err
			}
			return os.WriteFile(to, []byte(term.Redact(string(data))), 0o644)
		})
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}
