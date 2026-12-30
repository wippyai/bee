//go:build docker

package journeys

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// baseImage is the base of the product's coding recipe. The journey pulls
// nothing: the image is on the host or the tier cannot run.
const baseImage = "node@sha256:be23f54a88d34e8824c741b19b91064094f92c1c97b194144bfc8b50d67258e2"

// dockerName is the name Bee proposes for a new agy profile that runs in Docker.
const dockerName = "Antigravity CLI · Docker"

var profileName = regexp.MustCompile(`Name: ([^\n]+)`)

// The daemon binds the run's folders by their host paths.
func init() {
	if os.Getenv("BEE_E2E_DOCKER") == "daemon" {
		isolation = append(isolation, bee.WithRealPaths())
	}
}

func docker(t *testing.T, args ...string) string {
	t.Helper()
	var out, problem bytes.Buffer
	cmd := exec.Command("docker", args...)
	cmd.Stdout, cmd.Stderr = &out, &problem
	if err := cmd.Run(); err != nil {
		t.Fatalf("docker %s: %v: %s", strings.Join(args, " "), err, problem.String())
	}
	return strings.TrimSpace(out.String())
}

// containerStub installs the stub agy CLI as a program of its own, which a
// container runs, and names it as the installed agy executable. It returns the
// label the product's image of that program carries.
func (j *journey) containerStub(t *testing.T) string {
	t.Helper()
	help, err := os.ReadFile(filepath.Join(bee.Fixtures(), "driver-options", stub.HelpFile("agy")))
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(j.run.BinDir, "agy")
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	build := exec.Command("go", "build", "-trimpath", "-ldflags", "-s -w -X main.help="+base64.StdEncoding.EncodeToString(help),
		"-o", path, "./stub/cmd/agentstub")
	build.Dir, build.Env = bee.ModuleDir(), append(os.Environ(), "CGO_ENABLED=0")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("build the container stub: %v: %s", err, out)
	}
	j.run.Extra = append(j.run.Extra, "agy="+path)
	sum, err := exec.Command("sha256sum", path).Output()
	if err != nil {
		t.Fatal(err)
	}
	digest, _, _ := strings.Cut(string(sum), " ")
	return "bee.runtime.agy=" + digest
}

// removeContainerRun removes the image built from the stub of this run, the
// containers of that image and their home volumes.
func removeContainerRun(t *testing.T, label string) {
	t.Helper()
	for _, image := range strings.Fields(docker(t, "images", "-q", "--no-trunc", "--filter", "label="+label)) {
		for _, container := range strings.Fields(docker(t, "ps", "-aq", "--filter", "ancestor="+image)) {
			var mounts []struct{ Type, Name string }
			if err := json.Unmarshal([]byte(docker(t, "inspect", "--format", "{{json .Mounts}}", container)), &mounts); err != nil {
				t.Fatal(err)
			}
			docker(t, "rm", "--force", container)
			for _, mount := range mounts {
				if mount.Type == "volume" && strings.HasPrefix(mount.Name, "bee-home-") {
					docker(t, "volume", "rm", mount.Name)
				}
			}
		}
		docker(t, "rmi", "--force", image)
	}
}

// saveDockerProfile creates an agy profile that runs in Docker, selects it and
// returns the name it was saved under.
func (j *journey) saveDockerProfile(t *testing.T, d *bee.Display) string {
	t.Helper()
	j.openApp(t, d, "Agents", "SESSIONS")
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "3 profiles", "›Antigravity CLI"))
	j.do(t, d, "N opens a new profile", key(d, "n"), ui.WindowShows("Agents", "NEW AGENT PROFILE", "Run in: "))
	j.selectField(t, d, "Run in")
	frame := j.do(t, d, "run it in Docker", key(d, "right"), ui.WindowShows("Agents", "Run in: Docker coding agents"))
	w, _ := ui.Find(frame, "Agents")
	name := profileName.FindStringSubmatch(w.Body(frame))
	if name == nil {
		j.check(t, d, "the form names the profile", frame, errors.New("the form shows no name"))
	}
	saved := strings.TrimSpace(name[1])
	var stale error
	if saved != dockerName {
		stale = fmt.Errorf("the new profile is proposed as %q although it runs in Docker, want %q", saved, dockerName)
	}
	j.expect(t, "the proposed name says where the profile runs", frame, stale)
	j.do(t, d, "Ctrl+S saves", key(d, "ctrl+s"), ui.WindowShows("Agents", "4 profiles", saved))
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+saved))
	return saved
}

// decideDocker reads the request for the Docker network and approves it.
func (j *journey) decideDocker(t *testing.T, d *bee.Display) {
	t.Helper()
	j.do(t, d, "F4 lists the request", key(d, "f4"), ui.WindowReads("Needs you", "Docker network"))
	j.do(t, d, "Enter reads it", key(d, "enter"), ui.WindowReads("Needs you", "bee-coding", "A Approve D Deny"))
	j.approve(t, d)
}

// An agent profile with Docker placement runs its agent in a container, which
// takes a message and stops with its session.
func TestDockerAgent(t *testing.T) {
	if os.Getenv("BEE_E2E_DOCKER") != "daemon" {
		t.Fatal("run with BEE_E2E_DOCKER=daemon (make e2e-docker)")
	}
	docker(t, "image", "inspect", baseImage)
	j := start(t, "dk")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	label := j.containerStub(t)
	t.Cleanup(func() { removeContainerRun(t, label) })
	j.hive(t)
	d := j.display(t, bootSize)
	client := j.client(t, d, "coordinator")
	j.grant(t, d, client, "sessions", "Manage agent sessions", "bee.mcp:sessions")

	j.run.Record.Phase("profile")
	dockerTitle := "agy · " + j.saveDockerProfile(t, d)
	j.run.Record.Phase("start")
	j.do(t, d, "Enter opens the start form", key(d, "enter"), ui.WindowShows("Agents", "START AGENT", dockerTitle))
	frame := j.do(t, d, "start it", key(d, "enter"), either(term.HasText("1 Needs you"), ui.WindowShows(dockerTitle, stub.Ready("agy"))))
	if ok, _ := term.HasText("1 Needs you").Check(frame); ok {
		j.decideDocker(t, d)
	}
	j.see(t, d, "the agent in the container reaches its prompt", ui.WindowShows(dockerTitle, stub.Ready("agy")))
	containers := strings.Fields(docker(t, "ps", "-q", "--filter", "label="+label))
	var missing error
	if len(containers) != 1 {
		missing = fmt.Errorf("want one running container of the stub image, found %d", len(containers))
	}
	j.check(t, d, "one container runs the agent", d.Screen(), missing)

	j.run.Record.Phase("message")
	refs := j.sessionRefs(t, d, client)
	if len(refs) != 1 {
		j.check(t, d, "one session is listed", d.Screen(), fmt.Errorf("sessions %q", refs))
	}
	j.call(t, d, client, "session_send", map[string]any{"session": jsonValue(t, refs[0]), "input": "hello container", "operation_key": "hello"})
	j.see(t, d, "the message is typed in and answered", ui.WindowReads(dockerTitle, stub.Reply("agy", ""), "hello container"))

	j.run.Record.Phase("stop")
	j.closeWindow(t, d)
	j.openApp(t, d, "Agents", "1 session")
	j.do(t, d, "X asks to close the session", key(d, "x"), ui.WindowShows("Agents", "Close "))
	j.do(t, d, "confirm the close", key(d, "enter"), ui.WindowShows("Agents", "0 sessions"))
	var running error
	if left := docker(t, "ps", "-q", "--filter", "label="+label); left != "" {
		running = errors.New("the container runs after its session is closed")
	}
	j.check(t, d, "the container has stopped", d.Screen(), running)
}

// refusedStart starts a Docker profile and checks that the launch is refused
// and that the person reads one of reasons.
func (j *journey) refusedStart(t *testing.T, d *bee.Display, reasons ...string) {
	t.Helper()
	j.saveDockerProfile(t, d)
	j.do(t, d, "Enter opens the start form", key(d, "enter"), ui.WindowShows("Agents", "START AGENT"))
	refused := term.HasText("Agent launch failed")
	frame := j.do(t, d, "start it", key(d, "enter"), either(refused, term.HasText("1 Needs you")))
	if ok, _ := refused.Check(frame); !ok {
		j.decideDocker(t, d)
		frame = j.see(t, d, "the launch is refused", refused)
	}
	var unclear error
	if !slices.ContainsFunc(reasons, func(reason string) bool { return strings.Contains(ui.Flow(frame), reason) }) {
		unclear = fmt.Errorf("the refusal does not say why: none of %q is on screen", reasons)
	}
	j.expect(t, "the person reads why it cannot run", frame, unclear)
}

// An installed CLI that no Linux container can run is refused with the reason.
func TestDockerRefusedImage(t *testing.T) {
	if os.Getenv("BEE_E2E_DOCKER") != "daemon" {
		t.Fatal("run with BEE_E2E_DOCKER=daemon (make e2e-docker)")
	}
	j := start(t, "dk-image")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	script := filepath.Join(j.run.BinDir, "agy")
	if !slices.Contains(stub.Names, "agy") {
		t.Fatal("no agy stub")
	}
	j.run.Extra = append(j.run.Extra, "agy="+script)
	d := j.display(t, bootSize)
	j.refusedStart(t, d, "no Linux executable artifact")
}

// A Docker daemon that cannot be reached is named to the person.
func TestDockerUnreachable(t *testing.T) {
	if os.Getenv("BEE_E2E_DOCKER") != "unreachable" {
		t.Fatal("run with BEE_E2E_DOCKER=unreachable (make e2e-docker)")
	}
	j := start(t, "dk-down")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.containerStub(t)
	d := j.display(t, bootSize)
	j.refusedStart(t, d, "daemon", "docker.sock", "connect to Docker")
}

func init() {
	if os.Getenv("BEE_E2E_DOCKER") == "unreachable" {
		isolation = append(isolation, bee.WithoutDockerDaemon())
	}
}
