//go:build upgrade && previous

package journeys

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// BEE_PREV names the previous release of the same state format, whose state the
// binary under test carries on with.
func init() {
	if previous := os.Getenv("BEE_PREV"); previous != "" {
		isolation = append(isolation, bee.WithBind(bee.Bind{Env: "BEE_PREV", Source: previous, Name: "bee-prev"}))
	}
}

// install puts the binary at source where the run keeps its installed Bee, as
// an installer replaces one release with the next.
func install(t *testing.T, source, installed string) {
	t.Helper()
	from, err := os.Open(source)
	if err != nil {
		t.Fatal(err)
	}
	defer from.Close()
	next := installed + ".next"
	to, err := os.OpenFile(next, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o755)
	if err != nil {
		t.Fatal(err)
	}
	_, err = io.Copy(to, from)
	if err = errors.Join(err, to.Close()); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(next, installed); err != nil {
		t.Fatal(err)
	}
}

// A folder a person used with the previous release of the same state format
// opens under the binary under test with everything they made in it.
func TestUpgradeCarriesOn(t *testing.T) {
	previous := os.Getenv("BEE_PREV")
	if previous == "" {
		t.Fatal("set BEE_PREV to the previous release of the same state format")
	}
	j := start(t, "upgrade-carry")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	next := j.run.Binary
	j.run.Binary = filepath.Join(j.run.BinDir, "bee")
	install(t, previous, j.run.Binary)

	j.run.Record.Phase("previous release")
	j.hive(t)
	d := j.display(t, bootSize)
	j.openApp(t, d, "Processes", "PROCESSES", "goroutines")
	j.closeWindow(t, d)

	j.run.Record.Phase("previous release: application")
	a := &author{j: j, d: d, client: j.previousClient(t, d, "app-author"), overlay: "pantry"}
	j.grant(t, d, a.client, "authoring", "Build workspace applications", "bee.mcp:authoring")
	a.deliver(t, "0.1.0", pantry(t, pantryDatabase))
	j.review(t, d, "Install Pantry", "Install Pantry 0.1.0", "app-author · this bee",
		"Use an isolated application database named pantry")
	j.approve(t, d)
	j.startOffers(t, d, "Pantry", true)
	j.use(t, d)

	j.run.Record.Phase("previous release: client")
	j.grant(t, d, a.client, "sessions", "Manage agent sessions", "bee.mcp:sessions")
	offered, err := a.client.Tools(deadline(t))
	j.check(t, d, "the client lists its tools", d.Screen(), err)

	j.run.Record.Phase("previous release: agent")
	j.saveProfile(t, d, true)
	j.startSaved(t, d, term.HasText("1 Needs you"))
	j.do(t, d, "F4 opens the question", key(d, "f4"),
		ui.WindowReads("Needs you", "Trust this folder for "+savedTitle+"?", "A Approve D Deny"))
	j.approve(t, d)
	j.see(t, d, "the agent sees its folder trusted", ui.WindowShows(savedTitle, "folder trusted: yes", stub.Ready("agy")))
	j.tellIn(t, d, savedTitle, "the person writes to the agent", "count the jars", stub.Reply("agy", "count the jars"))
	j.closeWindow(t, d)
	j.openApp(t, d, "Agents", "1 session")
	j.see(t, d, "the session is listed with its conversation", ui.RowShows("Agents", carriedSession, "idle"))
	j.see(t, d, "its last answer is listed", ui.WindowShows("Agents", stub.Reply("agy", "count the jars")))
	j.closeWindow(t, d)
	refs := j.sessionRefs(t, d, a.client)
	if len(refs) != 1 {
		j.check(t, d, "the client lists one session", d.Screen(), fmt.Errorf("sessions %q", refs))
	}
	// One stock app stays open across the upgrade.
	j.openApp(t, d, "Settings", "BEE SETTINGS", "Theme ")
	a.client.Close()
	j.quit(t, d)

	j.run.Record.Phase("upgrade")
	install(t, next, j.run.Binary)
	kept := carried{client: a.client, tools: offered, session: refs[0], said: []string{"count the jars"},
		outcome: stub.Reply("agy", "count the jars")}
	for _, name := range []string{"first start", "second start"} {
		j.run.Record.Phase(name)
		j.carriesOn(t, &kept, name)
	}
}

// carriedSession is the title of the session of the previous release: its
// profile and its first prompt.
const carriedSession = savedTitle + " · count the jars"

// carried is what the person made under the previous release, and what they
// have said to its session since.
type carried struct {
	client  *bee.Client
	tools   []string
	session string
	said    []string
	// outcome is the line under the session in the list: the previous release
	// left its answer there, a message since leaves how its work ended.
	outcome string
	// started counts the sessions the saved profile starts after the upgrade.
	started int
}

// carriesOn starts the binary under test in the folder and checks on screen
// that everything the person made is there and works.
func (j *journey) carriesOn(t *testing.T, kept *carried, start string) {
	t.Helper()
	d := j.display(t, bootSize)
	j.see(t, d, "the open application is restored", ui.WindowShows("Settings", "BEE SETTINGS", "Theme "))
	j.quiet(t, d)

	j.startOffers(t, d, "Pantry", true)
	j.use(t, d)
	j.openApp(t, d, "Library", "LIBRARY", "▣ Pantry", "✓ Installed", "0.1.0")
	j.closeWindow(t, d)

	client, err := kept.client.Reconnect(deadline(t))
	j.check(t, d, "the paired client connects without pairing", d.Screen(), err)
	kept.client = client
	tools, err := client.Tools(deadline(t))
	if err == nil {
		for _, tool := range kept.tools {
			if !slices.Contains(tools, tool) {
				err = fmt.Errorf("the client loses the tool %s: %v", tool, tools)
			}
		}
	}
	j.check(t, d, "the paired client keeps its tools", d.Screen(), err)

	listed := fmt.Sprintf("%d session", 1+kept.started)
	j.openApp(t, d, "Agents", listed)
	j.see(t, d, "the session of the previous release is listed", ui.RowShows("Agents", carriedSession, "stopped · resumes on its next message"))
	j.see(t, d, "its last outcome is listed", ui.WindowShows("Agents", kept.outcome))

	message := "after the " + start
	j.call(t, d, client, "session_send", map[string]any{"session": jsonValue(t, kept.session), "input": message, "operation_key": message})
	j.see(t, d, "the message resumes the session and is answered", ui.WindowShows("Agents", "project · succeeded"))
	// A click selects the row, Enter opens it.
	if _, err := click(d, "Agents", "count the jars")(); err != nil {
		j.check(t, d, "select the session", d.Screen(), err)
	}
	j.do(t, d, "open the resumed session", key(d, "enter"),
		ui.FocusedPrints("folder trusted: yes", "agy stub received: [Bee message", message))
	kept.said = append(kept.said, message)
	kept.outcome = "project · succeeded"
	j.check(t, d, "the resumed agent continues its conversation", d.Screen(), conversationHolds(j.run.Dir, kept.said))
	j.closeWindow(t, d)

	j.openApp(t, d, "Agents", listed)
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "4 profiles", savedProfile))
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+savedProfile))
	asks := term.HasText("1 Needs you")
	started := j.startSaved(t, d, either(asks, ui.FocusedPrints("folder trusted: yes", stub.Ready("agy"))))
	var repeated error
	if ok, _ := asks.Check(started); ok {
		repeated = errors.New("the person is asked again for a folder they trusted")
	}
	j.check(t, d, "the saved profile starts with its folder trusted", started, repeated)
	kept.started++
	j.closeWindow(t, d)

	j.quiet(t, d)
	client.Close()
	j.quit(t, d)
}

// conversationHolds checks that one conversation of the stub agent holds every
// one of the messages.
func conversationHolds(run string, messages []string) error {
	var found []string
	err := filepath.WalkDir(run, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.Name() != "transcript_full.jsonl" {
			return err
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		for _, message := range messages {
			if !strings.Contains(string(data), message) {
				return nil
			}
		}
		found = append(found, path)
		return nil
	})
	if err != nil {
		return err
	}
	if len(found) != 1 {
		return fmt.Errorf("%d conversations hold %q", len(found), messages)
	}
	return nil
}

// quiet checks that no request waits in Needs you and Recent failures has no
// entry.
func (j *journey) quiet(t *testing.T, d *bee.Display) {
	t.Helper()
	needs := j.openApp(t, d, "Needs you", "NEEDS YOU", "0 pending")
	var asked error
	if bar := ui.TopBar(needs); bar.Alert != "" || bar.Failure {
		asked = fmt.Errorf("the bar shows alert %q, failure notice %t", bar.Alert, bar.Failure)
	}
	j.expect(t, "no request waits and no failure is told", needs, asked)
	j.closeWindow(t, d)
	failures := j.do(t, d, "Recent failures opens", choose(t, d, "Recent failures"),
		term.Where("the Recent failures panel", func(s term.Snapshot) bool { _, open := ui.RecentFailures(s); return open }))
	var recorded error
	if panel, _ := ui.RecentFailures(failures); panel.Count != 0 {
		recorded = fmt.Errorf("%d recent failures: %s", panel.Count, strings.Join(panel.Lines, " | "))
	}
	j.expect(t, "Recent failures is empty", failures, recorded)
	j.do(t, d, "close Recent failures", key(d, "esc"), term.Where("the desktop", func(s term.Snapshot) bool {
		_, open := ui.RecentFailures(s)
		return !open
	}))
}

// previousClient pairs a client on the previous release, whose request list
// names the access and leaves the client's name to the request's detail.
func (j *journey) previousClient(t *testing.T, d *bee.Display, name string) *bee.Client {
	t.Helper()
	pairing, err := j.run.Pair(deadline(t), name)
	if err != nil {
		t.Fatal(err)
	}
	j.see(t, d, "the bar asks for the person", term.HasText("1 Needs you"))
	j.review(t, d, "Read Bee documentation", "Pair external MCP client "+name)
	j.approve(t, d)
	client, err := pairing.Client(deadline(t))
	j.check(t, d, "the client is connected", d.Screen(), err)
	return client
}
