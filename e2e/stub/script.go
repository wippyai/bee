package stub

import (
	"strings"
)

// scriptFile, in the folder a stub agent works in, gives it answers to prompts
// written as a person writes them. A test writes it to stand the stub in for a
// model.
const scriptFile = ".e2e-stub.json"

// script is the content of scriptFile.
type script struct {
	// Banner is printed when the agent is ready.
	Banner string `json:"banner"`
	// Rules are tried in order; the first whose text the prompt holds answers.
	Rules []rule `json:"rules"`
}

type rule struct {
	When string   `json:"when"`
	Do   []action `json:"do,omitempty"`
	// Say is the answer. "{last}" in it is the answer of the last tool call.
	Say string `json:"say"`
}

// action calls a tool, or proposes an application as the propose line does.
type action struct {
	Call      string   `json:"call,omitempty"`
	Arguments string   `json:"arguments,omitempty"`
	Propose   []string `json:"propose,omitempty"`
}

func (a *agy) match(prompt string) (rule, bool) {
	for _, r := range a.script.Rules {
		if strings.Contains(prompt, r.When) {
			return r, true
		}
	}
	return rule{}, false
}

func (a *agy) perform(r rule) string {
	last := ""
	for _, step := range r.Do {
		if step.Call != "" {
			last = a.call(step.Call, step.Arguments)
		} else {
			last = a.propose(step.Propose)
		}
	}
	return strings.ReplaceAll(r.Say, "{last}", last)
}
