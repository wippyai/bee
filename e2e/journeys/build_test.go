package journeys

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// An agent in its own window proposes an application with Bee's tools; the
// person approves it from the request Bee shows, it opens by itself and it works
// from Start.
func TestAgentBuildsApp(t *testing.T) {
	j := start(t, "agent-build")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	d := j.display(t, bootSize)
	j.startAgy(t, d)
	if err := os.WriteFile(filepath.Join(j.run.Project, "pantry.json"), []byte(pantry(t, pantryDatabase)), 0o644); err != nil {
		t.Fatal(err)
	}
	j.tell(t, d, "the agent proposes the app", "propose pantry.json pantry 0.1.0", "proposed pantry 0.1.0")
	j.see(t, d, "Bee asks for the person", term.HasText("1 Needs you"))
	j.do(t, d, "F4 opens the request", key(d, "f4"), ui.WindowReads("Needs you", "Install Pantry 0.1.0", "A Approve D Deny",
		"Antigravity CLI", "It can", "Use an isolated application database named pantry"))
	j.approveInstall(t, d, "Pantry", "PANTRY LIST", "0 in stock")
	j.see(t, d, "the agent is told the outcome", atPrompt("Installed Pantry 0.1.0."))
	j.startOffers(t, d, "Pantry", true)
	j.use(t, d)
}
