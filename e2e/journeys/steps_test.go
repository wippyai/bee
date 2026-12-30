package journeys

import (
	"fmt"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// openApp opens an app from the Start menu and waits for what it shows.
func (j *journey) openApp(t *testing.T, d *bee.Display, app string, texts ...string) term.Snapshot {
	t.Helper()
	return j.do(t, d, "open "+app, choose(t, d, app), ui.WindowShows(app, texts...))
}

func (j *journey) closeWindow(t *testing.T, d *bee.Display) {
	t.Helper()
	j.do(t, d, "close the window", key(d, "ctrl+w"), windowClosed(d))
}

// windowClosed holds when the bar has fewer windows than it has at the call.
func windowClosed(d *bee.Display) term.Predicate {
	before := len(ui.TopBar(d.Screen()).Tabs)
	return term.Where("one window less", func(s term.Snapshot) bool { return len(ui.TopBar(s).Tabs) < before })
}

// click sends a left click to text inside the window titled title.
func click(d *bee.Display, title, text string) func() (term.Mark, error) {
	return func() (term.Mark, error) {
		s := d.Screen()
		w, ok := ui.Find(s, title)
		if !ok {
			return term.Mark{}, fmt.Errorf("no window %q", title)
		}
		at, ok := w.Locate(s, text)
		if !ok {
			return term.Mark{}, fmt.Errorf("window %q does not show %q", title, text)
		}
		return d.Click(at, term.Left)
	}
}

// review opens Needs you and the request whose title holds ask, and checks
// that its detail shows every one of texts.
func (j *journey) review(t *testing.T, d *bee.Display, ask string, texts ...string) term.Snapshot {
	t.Helper()
	j.do(t, d, "Needs you lists the request", choose(t, d, "Needs you"), ui.WindowShows("Needs you", ask))
	return j.do(t, d, "read the request", click(d, "Needs you", ask),
		ui.WindowReads("Needs you", append([]string{"A Approve D Deny"}, texts...)...))
}

// approve decides the open request and closes Needs you.
func (j *journey) approve(t *testing.T, d *bee.Display) {
	t.Helper()
	j.do(t, d, "approve", key(d, "a"), ui.WindowShows("Needs you", "Approved by you"))
	j.closeWindow(t, d)
}

func (j *journey) deny(t *testing.T, d *bee.Display) {
	t.Helper()
	j.do(t, d, "deny", key(d, "d"), ui.WindowShows("Needs you", "Denied by you"))
	j.closeWindow(t, d)
}

// hive gives the run's folder a hive, which outside clients and headless
// nodes need.
func (j *journey) hive(t *testing.T) {
	t.Helper()
	if err := j.run.HiveInit(deadline(t)); err != nil {
		t.Fatal(err)
	}
}

// client pairs an outside MCP client, which the person approves in Needs you.
func (j *journey) client(t *testing.T, d *bee.Display, name string) *bee.Client {
	t.Helper()
	pairing, err := j.run.Pair(deadline(t), name)
	if err != nil {
		t.Fatal(err)
	}
	j.see(t, d, "the bar asks for the person", term.HasText("1 Needs you"))
	listed := j.do(t, d, "Needs you lists the pairing", choose(t, d, "Needs you"), ui.WindowShows("Needs you", "Read Bee documentation"))
	var unnamed error
	if w, _ := ui.Find(listed, "Needs you"); !strings.Contains(w.Body(listed), name) {
		unnamed = fmt.Errorf("the list does not say %s asks", name)
	}
	j.expect(t, "the list names who asks", listed, unnamed)
	j.closeWindow(t, d)
	j.review(t, d, "Read Bee documentation", "Pair external MCP client "+name, "Bee shows its configuration once")
	j.approve(t, d)
	client, err := pairing.Client(deadline(t))
	j.check(t, d, "the client is connected", d.Screen(), err)
	return client
}

// call runs a tool of the client and fails the journey when it is refused.
func (j *journey) call(t *testing.T, d *bee.Display, c *bee.Client, tool string, arguments map[string]any) map[string]any {
	t.Helper()
	result, err := c.Call(deadline(t), tool, arguments)
	if err != nil {
		j.check(t, d, "call "+tool, d.Screen(), err)
	}
	value, _ := result.Value["value"].(map[string]any)
	if value == nil {
		value = result.Value
	}
	return value
}

// grant asks for traits as the client and the person approves them.
func (j *journey) grant(t *testing.T, d *bee.Display, c *bee.Client, key, ask string, traits ...string) {
	t.Helper()
	asked := j.call(t, d, c, "session", map[string]any{"operation": "request_access", "idempotency_key": key, "traits": traits, "reason": "e2e journey"})
	j.review(t, d, ask)
	j.approve(t, d)
	status := j.call(t, d, c, "session", map[string]any{"operation": "access_status", "approval_id": asked["approval_id"]})
	if status["status"] != "granted" {
		j.check(t, d, "the access is granted", d.Screen(), fmt.Errorf("access status %v", status["status"]))
	}
}

// startOffers opens Start, waits until the entry is listed or absent as asked,
// and closes it.
func (j *journey) startOffers(t *testing.T, d *bee.Display, label string, offered bool) {
	t.Helper()
	frame, err := ui.OpenStart(deadline(t), d.Terminal)
	if err == nil {
		frame, err = d.WaitFor(deadline(t), ui.StartOffers(label, offered))
	}
	what := "Start offers " + label
	if !offered {
		what = "Start no longer offers " + label
	}
	j.check(t, d, what, frame, err)
	j.do(t, d, "close Start", key(d, "esc"), ui.StartClosed())
}

// expect records a frame against a condition the product ought to meet and
// lets the journey continue, so that one defect does not hide the steps after
// it.
func (j *journey) expect(t *testing.T, action string, frame term.Snapshot, err error) {
	t.Helper()
	entry, recordErr := j.run.Record.Frame(action, frame, err)
	if recordErr != nil {
		t.Fatalf("record %s: %v", action, recordErr)
	}
	if err != nil {
		t.Errorf("%s: %v\nframe %s", action, err, bee.HostPath(entry.Files.PNG))
	}
}
