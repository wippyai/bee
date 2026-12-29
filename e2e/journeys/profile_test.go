package journeys

import (
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

const (
	savedProfile = "Antigravity CLI · local"
	savedTitle   = "agy · " + savedProfile
)

// selectField moves the form's selection down to the field named label.
func (j *journey) selectField(t *testing.T, d *bee.Display, label string) {
	t.Helper()
	selected := func(s term.Snapshot) string {
		w, ok := ui.Find(s, "Agents")
		if !ok {
			return ""
		}
		return strings.Join(w.SelectedRows(s), "\n")
	}
	for range 120 {
		before := selected(d.Screen())
		if strings.HasPrefix(before, label) {
			return
		}
		mark, err := d.Key("tab")
		if err == nil {
			_, err = d.WaitFor(deadline(t), term.Where("the next field", func(s term.Snapshot) bool {
				now := selected(s)
				return now != "" && now != before
			}), term.After(mark))
		}
		if err != nil {
			j.check(t, d, "move to the next field", d.Screen(), err)
		}
	}
	j.check(t, d, "find the field "+label, d.Screen(), errors.New("the form has no such field"))
}

// saveProfile creates an agy profile through the form, with the folder trust
// of the person when trusted.
func (j *journey) saveProfile(t *testing.T, d *bee.Display, trusted bool) {
	t.Helper()
	j.openApp(t, d, "Agents", "SESSIONS")
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "3 profiles", "›Antigravity CLI"))
	j.do(t, d, "N opens a new profile", key(d, "n"), ui.WindowShows("Agents", "NEW AGENT PROFILE", "Name: "+savedProfile))
	if trusted {
		j.do(t, d, "Ctrl+P shows the advanced fields", key(d, "ctrl+p"), ui.WindowShows("Agents", "Ctrl+P Basic fields"))
		j.selectField(t, d, "Folder trust")
		j.do(t, d, "trust the approved folder", key(d, "right", "right"), ui.WindowShows("Agents", "›Folder trust: approved-workdir"))
	}
	j.do(t, d, "Ctrl+S saves", key(d, "ctrl+s"), ui.WindowShows("Agents", "4 profiles", savedProfile))
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+savedProfile))
}

// startSaved opens the start form of the selected saved profile and starts it,
// then waits for what the start leads to.
func (j *journey) startSaved(t *testing.T, d *bee.Display, want term.Predicate) term.Snapshot {
	t.Helper()
	j.do(t, d, "Enter opens the start form", key(d, "enter"), ui.WindowShows("Agents", "START AGENT", savedTitle))
	return j.do(t, d, "start it", key(d, "enter"), want)
}

// either holds when one of the predicates does.
func either(a, b term.Predicate) term.Predicate {
	return term.Predicate{Name: a.Name + " or " + b.Name, Check: func(s term.Snapshot) (bool, string) {
		okA, seenA := a.Check(s)
		okB, seenB := b.Check(s)
		return okA || okB, seenA + "; " + seenB
	}}
}

// statedOnce refuses a folder trust card that states its grant other than as
// one that lasts until revoked.
func statedOnce(card term.Snapshot) error {
	w, ok := ui.Find(card, "Needs you")
	if !ok {
		return errors.New("Needs you is not on screen")
	}
	prose := w.Prose(card)
	for _, wrong := range []string{"One action", "This action", "remembers your approval"} {
		if strings.Contains(prose, wrong) {
			return fmt.Errorf("the card says %q", wrong)
		}
	}
	if n := strings.Count(strings.ToLower(prose), "until you revoke it"); n != 1 {
		return fmt.Errorf("the card says how long the grant lasts %d times", n)
	}
	return nil
}

// A saved profile that trusts its folder asks the person before the first
// start there: a refusal starts nothing, an approval is remembered.
func TestFolderTrust(t *testing.T) {
	j := start(t, "folder-trust")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	d := j.display(t, bootSize)
	j.saveProfile(t, d, true)

	asks := term.HasText("1 Needs you")
	ready := ui.WindowShows(savedTitle, stub.Ready("agy"))
	frame := j.startSaved(t, d, either(asks, ready))
	if ok, _ := asks.Check(frame); !ok {
		j.check(t, d, "Bee asks to trust the folder", frame,
			errors.New("the agent starts without asking the person to trust its folder"))
	}

	j.run.Record.Phase("deny")
	question := []string{"Trust ", "/project for " + savedTitle + "?"}
	card := j.do(t, d, "F4 opens the question", key(d, "f4"), ui.WindowReads("Needs you", append(slices.Clone(question), "A Approve D Deny")...))
	j.expect(t, "the card states the grant once", card, statedOnce(card))
	j.deny(t, d)
	j.see(t, d, "the refusal is told", term.HasText("Folder trust was not approved"))
	j.do(t, d, "Esc leaves the failed start", key(d, "esc"), ui.WindowShows("Agents", "SESSIONS", "No sessions yet"))

	j.run.Record.Phase("approve")
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "4 profiles"))
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+savedProfile))
	j.startSaved(t, d, asks)
	j.do(t, d, "F4 opens the question", key(d, "f4"), ui.WindowReads("Needs you", append(slices.Clone(question), "A Approve D Deny")...))
	j.approve(t, d)
	j.see(t, d, "the agent sees its folder trusted", ui.WindowShows(savedTitle, "folder trusted: yes", stub.Ready("agy")))
	j.closeWindow(t, d)

	j.run.Record.Phase("again")
	j.openApp(t, d, "Agents", "1 session")
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "4 profiles"))
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+savedProfile))
	again := j.startSaved(t, d, either(asks, ui.FocusedPrints("folder trusted: yes", stub.Ready("agy"))))
	var repeated error
	if ok, _ := asks.Check(again); ok {
		repeated = errors.New("the person is asked again for a folder they trusted")
	}
	j.check(t, d, "the grant is reused", again, repeated)
}
