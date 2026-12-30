package journeys

import (
	"testing"

	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

// The card of an agent that asks for more says who asks, for what, why and for
// how long, and a refusal reaches the agent.
func TestAccessCard(t *testing.T) {
	j := start(t, "access-card")
	if err := j.run.Login(); err != nil {
		t.Fatal(err)
	}
	d := j.display(t, bootSize)
	j.startAgy(t, d)
	j.tell(t, d, "the agent asks for more",
		`call session {"operation":"request_access","idempotency_key":"more","traits":["bee.app:runtime"],"reason":"run the pantry tools"}`,
		"session ok")
	j.see(t, d, "Bee asks for the person", term.HasText("1 Needs you"))
	j.do(t, d, "F4 opens the request", key(d, "f4"), ui.WindowReads("Needs you",
		"Let this agent session use Open apps on your desktop?", "From: Antigravity CLI", "Access: Open apps on your desktop",
		"Reason: run the pantry tools", "Lasts: For this agent session", "Decide by:",
		"Other requests still need your approval. You can remove access at any time.", "A Approve D Deny"))
	j.deny(t, d)
	j.see(t, d, "the agent is told of the refusal", atPrompt("was denied: Let this agent session use Open apps on your desktop?", "It asks: run the pantry tools"))
}
