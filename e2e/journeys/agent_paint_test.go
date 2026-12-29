package journeys

import (
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/ui"
)

// sizeLine is what stty size prints: rows and columns.
var sizeLine = regexp.MustCompile(`(?m)^\d+ \d+$`)

// reportAgentSize makes the provider's stub print its starting terminal size.
func (j *journey) reportAgentSize(t *testing.T, provider string) {
	t.Helper()
	path := filepath.Join(j.run.BinDir, provider)
	script, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	launch, found := strings.CutPrefix(string(script), "#!/bin/sh\n")
	if !found {
		t.Fatalf("the %s launcher is %q", provider, script)
	}
	// Version and login probes run on pipes and print nothing extra.
	if err := os.WriteFile(path, []byte("#!/bin/sh\n[ -t 0 ] && [ -t 1 ] && stty size\n"+launch), 0o755); err != nil {
		t.Fatal(err)
	}
}

// An agent CLI starts at the size of the window that shows it.
func TestAgentFirstPaint(t *testing.T) {
	j := start(t, "agent-paint")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	driver := drivers[1]
	j.reportAgentSize(t, driver.provider)
	d := j.display(t, bootSize)
	title := driver.provider + " · " + driver.profile
	j.do(t, d, "open Agents", choose(t, d, "Agents"), ui.WindowShows("Agents", "SESSIONS", "No sessions yet"))
	j.do(t, d, "N lists the profiles", key(d, "n"), ui.WindowShows("Agents", "PROFILES", "›"+drivers[0].profile))
	j.do(t, d, "down to "+driver.profile, key(d, "down"), ui.WindowShows("Agents", "›"+driver.profile))
	j.do(t, d, "choose "+driver.profile, key(d, "enter"), ui.WindowShows("Agents", "START AGENT", title))
	frame := j.do(t, d, "start "+driver.provider, key(d, "enter"), ui.WindowShows(title, stub.Ready(driver.provider)))
	window, _ := ui.Find(frame, title)
	want := fmt.Sprintf("%d %d", window.Rect.H-2, window.Rect.W-2)
	got := sizeLine.FindString(window.Body(frame))
	var fault error
	if got != want {
		fault = fmt.Errorf("the agent CLI of a %s window starts at %q", want, got)
		entry, recordErr := j.run.Record.Frame("start size of "+driver.provider, frame, fault)
		if recordErr != nil {
			t.Fatal(recordErr)
		}
		t.Errorf("%v\nframe %s", fault, entry.Files.PNG)
	}
	j.quit(t, d)
}
