//go:build live

package journeys

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
	"time"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// The paths of the harness namespace the live tier's program and login are
// bound to.
const (
	agyBind  = "BEE_E2E_AGY"
	userBind = "BEE_E2E_AGY_HOME"
	userHome = "/srv/e2e/user"
)

const (
	liveProfile = "Antigravity CLI · local"
	liveTitle   = "agy · " + liveProfile
)

// liveStep bounds one step that waits for a model.
func liveStep() time.Duration {
	if stubbed() {
		return stepBound
	}
	return 8 * time.Minute
}

// The live tier names the configured program and account, which the namespace
// binds: the program alone, and the one account folder agents log in from.
func init() {
	if stubbed() {
		return
	}
	config, err := bee.ReadLiveConfig(os.Getenv("BEE_E2E_LIVE"))
	if err != nil {
		return
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return
	}
	isolation = append(isolation,
		bee.WithBind(bee.Bind{Env: agyBind, Source: config.Agy, Name: "agy/agy"}),
		bee.WithBind(bee.Bind{Env: userBind, Source: filepath.Join(home, ".agy-profiles", config.Account), Name: "user/.agy-profiles/" + config.Account}))
}

// atSign matches an account address, whole or cut.
const atSign = `[^\s│]+@[^\s│]*`

// prompts are the questions agy asks in its window before it acts.
var prompts = []string{"Do you trust", "Allow calling this tool?", "Do you want to proceed", "Allow reading", "Allow access"}

// live is a journey with the real agy.
type live struct {
	*journey
	t      *testing.T
	d      *bee.Display
	guard  *bee.Guard
	config bee.LiveConfig
	turns  int
}

// spend charges turns to the budget before they are started.
func (l *live) spend(turns int, what string) {
	l.t.Helper()
	if l.turns += turns; l.turns > l.config.TurnBudget {
		l.t.Fatalf("%s takes the journey to %d turns, over its budget of %d", what, l.turns, l.config.TurnBudget)
	}
}

// await waits for a model: the predicate holds, or agy asks a question of its
// own, which fails the step.
func (l *live) await(action string, want term.Predicate, send ...func() (term.Mark, error)) term.Snapshot {
	l.t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), liveStep())
	defer cancel()
	asked := func(s term.Snapshot) string {
		for _, prompt := range prompts {
			if strings.Contains(ui.Flow(s), prompt) {
				return prompt
			}
		}
		return ""
	}
	either := term.Predicate{Name: want.Name, Check: func(s term.Snapshot) (bool, string) {
		if prompt := asked(s); prompt != "" {
			return true, "agy asks " + prompt
		}
		return want.Check(s)
	}}
	var opts []term.WaitOption
	var err error
	if len(send) > 0 {
		var mark term.Mark
		if mark, err = send[0](); err == nil {
			opts = append(opts, term.Transition(mark))
		}
	}
	var frame term.Snapshot
	if err == nil {
		frame, err = l.d.WaitFor(ctx, either, opts...)
	}
	if err == nil {
		if prompt := asked(frame); prompt != "" {
			err = fmt.Errorf("agy asks a question of its own: %s", prompt)
		}
	}
	return l.check(l.t, l.d, action, frame, err)
}

// reads holds when the agy window reads every one of texts.
func reads(texts ...string) term.Predicate {
	return term.Predicate{Name: fmt.Sprintf("the agy window reading %q", texts), Check: func(s term.Snapshot) (bool, string) {
		prose, ok := ui.Prose(s, liveTitle)
		if !ok {
			return false, "no agy window"
		}
		for _, text := range texts {
			if !strings.Contains(prose, text) {
				return false, fmt.Sprintf("the window does not read %q", text)
			}
		}
		return true, "read"
	}}
}

// idle holds when agy waits at its prompt and the window reads every one of
// texts.
func idle(texts ...string) term.Predicate {
	read := reads(texts...)
	return term.Predicate{Name: fmt.Sprintf("agy at its prompt, reading %q", texts), Check: func(s term.Snapshot) (bool, string) {
		prose, ok := ui.Prose(s, liveTitle)
		if !ok {
			return false, "no agy window"
		}
		if !strings.Contains(prose, "? for shortcuts") || strings.Contains(prose, "esc to cancel") {
			return false, "agy is not at its prompt"
		}
		return read.Check(s)
	}}
}

// framed holds when the agy window is or is not drawn with a frame: maximized
// it fills the screen under the bar.
func framed(want bool) term.Predicate {
	at := idle()
	return term.Predicate{Name: fmt.Sprintf("%s, framed: %t", at.Name, want), Check: func(s term.Snapshot) (bool, string) {
		if _, ok := ui.Find(s, liveTitle); ok != want {
			return false, fmt.Sprintf("framed: %t", ok)
		}
		return at.Check(s)
	}}
}

// prompt types a turn into the agy window and waits for its answer. The answer
// holds words that the prompt does not spell.
func (l *live) prompt(action, text, end string, answer ...string) term.Snapshot {
	l.t.Helper()
	l.spend(1, action)
	mark, err := l.d.Type(text)
	if err == nil {
		_, err = l.d.WaitFor(deadline(l.t), reads(end), term.After(mark))
	}
	if err != nil {
		l.check(l.t, l.d, action+": type", l.d.Screen(), err)
	}
	return l.await(action, idle(answer...), key(l.d, "enter"))
}

// confirm checks that every agent window alive runs the live model.
func (l *live) confirm(action string, windows int) {
	l.t.Helper()
	found, err := l.guard.Confirm()
	if err == nil && found != windows {
		err = fmt.Errorf("%d agent windows are alive, want %d", found, windows)
	}
	l.check(l.t, l.d, action, l.d.Screen(), err)
}

func (l *live) send(client *bee.Client, session any, key, input string) {
	l.t.Helper()
	l.spend(1, "a message to the session")
	l.call(l.t, l.d, client, "session_send", map[string]any{"session": session, "input": input, "operation_key": key})
}

// noAddress refuses recorded text that holds an account address.
func noAddress(artifacts string) error {
	address := regexp.MustCompile(`[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+\.[A-Za-z]{2,}`)
	return filepath.WalkDir(artifacts, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || strings.HasSuffix(path, ".png") {
			return err
		}
		data, err := os.ReadFile(path)
		if err == nil && address.Match(data) {
			err = fmt.Errorf("artifact %s holds an address", bee.HostPath(path))
		}
		return err
	})
}

// The goal of the live tier: the real agy starts from Agents with its folder
// trusted through Needs you, uses Bee's tools without asking, takes messages
// idle and busy, opens a peer, builds an application that the person only
// approves, and resumes its conversation after Bee restarts.
func TestLiveGoal(t *testing.T) {
	config, program := liveSetup(t)
	term.HidePattern(atSign)
	var run *bee.Run
	// Registered before the run, so that it follows the run's close: what agy
	// wrote about the account goes, the redacted artifacts stay.
	t.Cleanup(func() {
		// A stub holds no account: its run stays for reading.
		if run == nil || stubbed() {
			return
		}
		for _, dir := range []string{run.Home, run.Project} {
			if err := os.RemoveAll(dir); err != nil {
				t.Error(err)
			}
		}
		if err := noAddress(run.Artifacts); err != nil {
			t.Error(err)
		}
	})
	j := start(t, "live-goal")
	run = j.run
	run.Record.AllowForeignGlyphs()
	placeAgy(t, run, config, program)
	guard := run.Guard(bee.Limits{Agent: program, Model: config.Model, Agents: 2,
		MinAvailable: 20 << 30, MaxResident: 6 << 30})
	t.Cleanup(func() {
		if err := guard.Stop(); err != nil {
			t.Error(err)
		}
		t.Log(guard.Usage())
	})
	l := &live{journey: j, t: t, guard: guard, config: config}
	j.hive(t)
	l.d = j.display(t, term.Size{Cols: 170, Rows: 50})
	d := l.d
	client := j.client(t, d, "coordinator")
	j.grant(t, d, client, "sessions", "Manage agent sessions", "bee.mcp:sessions")

	run.Record.Phase("start")
	j.openApp(t, d, "Agents", "SESSIONS")
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "›Antigravity CLI"))
	j.do(t, d, "N opens a new profile", key(d, "n"), ui.WindowShows("Agents", "NEW AGENT PROFILE", "Name: "+liveProfile))
	for _, field := range []struct{ label, value string }{{"Account (optional):", config.Account}, {"Model:", config.Model}} {
		j.selectField(t, d, field.label)
		j.do(t, d, "name the "+field.label, func() (term.Mark, error) { return d.Type(field.value) },
			ui.WindowShows("Agents", field.label+" "+field.value))
	}
	j.do(t, d, "Ctrl+P shows the advanced fields", key(d, "ctrl+p"), ui.WindowShows("Agents", "Ctrl+P Basic fields"))
	j.selectField(t, d, "Folder trust")
	j.do(t, d, "trust the approved folder", key(d, "right", "right"), ui.WindowShows("Agents", "›Folder trust: approved-workdir"))
	saved := j.do(t, d, "Ctrl+S saves", key(d, "ctrl+s"), either(ui.WindowShows("Agents", liveProfile, "profiles"), ui.WindowShows("Agents", "APPROVE PROFILE PERMISSIONS")))
	if saved.Contains("APPROVE PROFILE PERMISSIONS") {
		j.do(t, d, "approve the profile's permissions", key(d, "enter"), ui.WindowShows("Agents", liveProfile, "profiles"))
	}
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+liveProfile))
	j.do(t, d, "Enter opens the start form", key(d, "enter"), ui.WindowShows("Agents", "START AGENT", liveTitle))
	l.await("Bee asks to trust the folder", term.HasText("1 Needs you"), key(d, "enter"))
	j.do(t, d, "F4 opens the question", key(d, "f4"), ui.WindowReads("Needs you", "Trust ", "A Approve D Deny"))
	j.approve(t, d)
	l.await("agy reaches its prompt with no trust prompt", idle())
	l.confirm("the agent runs the live model", 1)
	j.do(t, d, "F11 maximizes the window", key(d, "f11"), framed(false))

	run.Record.Phase("idle")
	listed := j.sessionRefs(t, d, client)
	if len(listed) != 1 {
		j.check(t, d, "one session is listed", d.Screen(), fmt.Errorf("sessions %q", listed))
	}
	session := jsonValue(t, listed[0])
	l.send(client, session, "idle", "Reply with the two words PONG and IDLE joined by a hyphen, and nothing else.")
	l.await("a message to the idle window is typed in and answered", idle("PONG-IDLE"))

	run.Record.Phase("tools")
	l.prompt("two Bee tools need no prompt of agy", "Call the Bee MCP tool capabilities, then the Bee MCP tool session_list. "+
		"Then reply with the words TOOLS and DONE joined by a hyphen.", "TOOLS and DONE joined by a hyphen.", "TOOLS-DONE")

	run.Record.Phase("busy")
	l.send(client, session, "busy-1", "Write forty words about a lighthouse, then the words MARK and ONE joined by a hyphen.")
	l.send(client, session, "busy-2", "Reply with the words MARK and TWO joined by a hyphen, and nothing else.")
	l.send(client, session, "busy-3", "Reply with the words MARK and THREE joined by a hyphen, and nothing else.")
	frame := l.await("the busy agent takes each message once, in order", idle("MARK-ONE", "MARK-TWO", "MARK-THREE"))
	prose, _ := ui.Prose(frame, liveTitle)
	var order error
	one, two, three := strings.Index(prose, "MARK-ONE"), strings.Index(prose, "MARK-TWO"), strings.Index(prose, "MARK-THREE")
	if !(one < two && two < three) || strings.Count(prose, "the words MARK and TWO") > 1 || strings.Count(prose, "the words MARK and THREE") > 1 {
		order = errors.New("the messages do not arrive once each in the order sent")
	}
	l.expect(t, "the messages arrive once each, in order", frame, order)

	run.Record.Phase("peer")
	l.spend(1, "the peer's turn")
	l.prompt("the agent opens a peer and exchanges a message", "Use Bee's session tools. Find your saved profile with the profile tool, operation list. "+
		"Open a second agy session with that profile as spec.profile, so that it runs your account and model, "+
		"passing your current working folder explicitly as spec.workdir. Send it the message: reply with the words PEER and PONG joined by a hyphen. "+
		"Await its answer. Then reply with that answer, followed by the words PEER and DONE joined by a hyphen.", "PEER and DONE joined by a hyphen.", "PEER-PONG", "PEER-DONE")
	l.confirm("the peer runs the live model", 2)
	needs := d.Screen()
	var asked error
	if needs.Contains("Needs you") && needs.Contains("1 Needs you") {
		asked = errors.New("opening the peer asks the person again")
	}
	l.expect(t, "the peer starts without a new question", needs, asked)
	j.do(t, d, "F11 restores the window", key(d, "f11"), framed(true))

	run.Record.Phase("build")
	// The goal, and the turn Bee starts to tell the agent it is installed.
	l.spend(2, "building the application")
	text := "Build a small Bee application and request its installation, using Bee's docs, overlay and delivery tools. " +
		"Its title is Marker Notes. It has one list view with the heading MARKER NOTES and a line that reads N notes, N being their number. " +
		"The key A adds a note named note N and the key D deletes the last note. Do not ask me anything."
	mark, err := d.Type(text)
	if err == nil {
		_, err = d.WaitFor(deadline(t), reads("Do not ask me anything."), term.After(mark))
	}
	j.check(t, d, "type the goal", d.Screen(), err)
	l.await("the only question is the install approval", term.HasText("1 Needs you"), key(d, "enter"))
	j.do(t, d, "F4 opens the request", key(d, "f4"), ui.WindowReads("Needs you", "Install Marker Notes", "A Approve D Deny"))
	l.await("approve, and the application opens", tabbed("Marker Notes"), key(d, "a"))
	j.closeWindow(t, d)
	j.see(t, d, "the application shows its empty list", ui.WindowShows("Marker Notes", "0 notes"))
	j.do(t, d, "A adds a note", key(d, "a"), ui.WindowShows("Marker Notes", "1 notes", "note 1"))
	j.do(t, d, "A adds another", key(d, "a"), ui.WindowShows("Marker Notes", "2 notes", "note 2"))
	j.do(t, d, "D deletes the last", key(d, "d"), ui.WindowShows("Marker Notes", "1 notes", "note 1"))
	j.closeWindow(t, d)
	l.await("the agent hears that it is installed", idle())

	run.Record.Phase("restart")
	j.quit(t, d)
	d = j.display(t, term.Size{Cols: 170, Rows: 50})
	l.d = d
	l.send(client, session, "resume", "Reply with the second word of your first reply in this conversation, joined by a hyphen to the word RESUMED, and nothing else.")
	j.openApp(t, d, "Agents", "2 sessions")
	// The row of the session shows its last reply.
	l.await("the message resumes the session, which answers from the same conversation", ui.RowShows("Agents", "IDLE-RESUMED"))
	l.confirm("one agent is resumed on the live model", 1)
	windows, err := guard.Windows()
	if err == nil && (len(windows) != 1 || !strings.Contains(windows[0].Command, "--conversation")) {
		err = errors.New("the resumed agent does not continue a conversation")
	}
	j.check(t, d, "the agent continues its conversation", d.Screen(), err)
	t.Logf("turns started: %d of %d", l.turns, config.TurnBudget)
	j.quit(t, d)
}
