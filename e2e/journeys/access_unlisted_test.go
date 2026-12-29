package journeys

import (
	"testing"

	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// An agent asks for an application's tools that its profile does not list: the
// card says so, the person chooses in a form with nothing preselected to keep
// them on the profile as requestable, and the agent then calls them.
func TestAccessCardOutsideProfile(t *testing.T) {
	j := start(t, "access-unlisted")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	j.hive(t)
	d := j.display(t, bootSize)

	j.run.Record.Phase("install")
	a := j.newAuthor(t, d, "pantry")
	a.deliver(t, "0.1.0", pantry(t, pantryDatabase, pantryTools))
	j.review(t, d, "Install Pantry", "Install Pantry 0.1.0", "It can", "Let agents you enable call app.pantry.app:count")
	j.approveInstall(t, d, "Pantry", "PANTRY LIST", "0 in stock")

	j.run.Record.Phase("ask")
	j.saveProfile(t, d, false)
	j.startSaved(t, d, ui.WindowShows(savedTitle, stub.Ready("agy")))
	trait := j.traitID(t, d, a.client, "Pantry")
	j.tellIn(t, d, savedTitle, "the agent asks for the pantry's tools",
		`call session {"operation":"request_access","idempotency_key":"pantry","traits":["`+trait+`"],"reason":"count the jars"}`,
		"session ok")
	j.see(t, d, "Bee asks for the person", term.HasText("1 Needs you"))
	card := []string{"Add Pantry, not on this agent's profile, to this session?", "count the jars", "A Approve D Deny"}
	j.do(t, d, "F4 opens the request", key(d, "f4"), ui.WindowReads("Needs you", card...))

	j.run.Record.Phase("decide")
	j.do(t, d, "A opens the decision form", key(d, "a"), ui.WindowReads("Needs you", "ACCESS", "Profile: "+savedProfile, "Decision Choose", "Decide"))
	j.do(t, d, "nothing is decided without a choice", key(d, "ctrl+s"), ui.WindowReads("Needs you", "Choose a decision"))
	j.do(t, d, "choose to keep the tools requestable", key(d, "right", "right"), ui.WindowReads("Needs you", "Allow and add to profile as requestable"))
	j.do(t, d, "Ctrl+S decides", key(d, "ctrl+s"), ui.WindowReads("Needs you", "Allowed for this session and added to the profile as requestable"))
	j.closeWindow(t, d)

	j.run.Record.Phase("use")
	j.see(t, d, "the agent is told", atPromptOf(savedTitle, "approved"))
	j.tellIn(t, d, savedTitle, "the agent calls the application's tool", "call pantry_count {}", "pantry_count ok", `"jars":7`)

	j.run.Record.Phase("profile")
	j.closeWindow(t, d)
	j.openApp(t, d, "Agents", "1 session")
	j.do(t, d, "P lists the profiles", key(d, "p"), ui.WindowShows("Agents", "4 profiles"))
	j.do(t, d, "select the saved profile", key(d, "down"), ui.WindowShows("Agents", "›"+savedProfile))
	j.do(t, d, "E edits it", key(d, "e"), ui.WindowShows("Agents", "Name: "+savedProfile))
	j.do(t, d, "the advanced fields list the trait", key(d, "ctrl+p"), ui.WindowShows("Agents", "Ctrl+P Basic fields"))
	j.selectField(t, d, "Traits: [requestable] Pantry")
}
