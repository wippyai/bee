package journeys

import (
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// drivers are the stub drivers in the order the profile list offers them.
var drivers = []struct{ provider, profile string }{
	{"agy", "Antigravity CLI"},
	{"claude", "Claude Code"},
	{"codex", "Codex CLI"},
}

// stubProcess is the one running stub of a provider.
func (j *journey) stubProcess(t *testing.T, provider string) bee.Process {
	t.Helper()
	list, err := j.run.Processes()
	if err != nil {
		t.Fatal(err)
	}
	var found []bee.Process
	for _, p := range list {
		if strings.Contains(p.Command, stub.Flag+" "+provider+" ") {
			found = append(found, p)
		}
	}
	if len(found) != 1 {
		t.Fatalf("want one running %s stub, found %s", provider, bee.Describe(found))
	}
	return found[0]
}

func TestAgentWindow(t *testing.T) {
	j := start(t, "agent-window")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	d := j.display(t, bootSize)
	for index, driver := range drivers {
		ok := t.Run(driver.provider, func(t *testing.T) {
			title := driver.provider + " · " + driver.profile
			j.do(t, d, "open Agents", choose(t, d, "Agents"), ui.WindowShows("Agents", "SESSIONS", "No sessions yet"))
			j.do(t, d, "N lists the profiles", key(d, "n"), ui.WindowShows("Agents", "PROFILES", "›"+drivers[0].profile, drivers[1].profile, drivers[2].profile))
			for i := 1; i <= index; i++ {
				j.do(t, d, "down to "+drivers[i].profile, key(d, "down"), ui.WindowShows("Agents", "›"+drivers[i].profile))
			}
			j.do(t, d, "choose "+driver.profile, key(d, "enter"), ui.WindowShows("Agents", "START AGENT", title))
			j.do(t, d, "start "+driver.provider, key(d, "enter"), ui.WindowShows(title, stub.Ready(driver.provider)))
			running := j.stubProcess(t, driver.provider)

			line := "hello " + driver.provider
			j.do(t, d, "type a line", func() (term.Mark, error) { return d.Type(line) }, ui.WindowShows(title, "> "+line))
			j.do(t, d, "the stub replies", key(d, "enter"), ui.WindowShows(title, stub.Reply(driver.provider, line)))
			j.do(t, d, "close the view", key(d, "ctrl+w"), ui.NoWindows())

			j.do(t, d, "the session stays listed", choose(t, d, "Agents"), ui.WindowShows("Agents", "1 session", "›"+title))
			j.do(t, d, "X asks to close the session", key(d, "x"), ui.WindowShows("Agents", "Close "+driver.profile+"?"))
			j.do(t, d, "confirm the close", key(d, "enter"), ui.WindowShows("Agents", "0 sessions"))
			err := j.run.AwaitExit(deadline(t), running)
			j.check(t, d, "the agent process has exited", d.Screen(), err)
			j.do(t, d, "close Agents", key(d, "ctrl+w"), ui.NoWindows())
		})
		if !ok {
			t.FailNow()
		}
	}
	j.quit(t, d)
}
