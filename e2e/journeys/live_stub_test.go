//go:build live

package journeys

import (
	_ "embed"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
)

// stubbed reports that the harness's agy stub stands in for agy and its model,
// which finds the faults of the journey itself at no cost.
func stubbed() bool { return os.Getenv("BEE_E2E_LIVE_STUB") == "1" }

// liveSetup is the configuration of the journey and the program its agent
// windows execute.
func liveSetup(t *testing.T) (bee.LiveConfig, string) {
	t.Helper()
	if stubbed() {
		self, err := os.Executable()
		if err != nil {
			t.Fatal(err)
		}
		return bee.LiveConfig{Account: "stub", Model: bee.LiveModel, TurnBudget: 20}, self
	}
	config, err := bee.ReadLiveConfig(os.Getenv("BEE_E2E_LIVE"))
	if err != nil {
		t.Fatal(err)
	}
	program := os.Getenv(agyBind)
	if program == "" {
		t.Fatal("the harness namespace binds no agy: set BEE and BEE_E2E_LIVE")
	}
	return config, program
}

// placeAgy puts agy and its account before the run.
func placeAgy(t *testing.T, run *bee.Run, config bee.LiveConfig, program string) {
	t.Helper()
	home := userHome
	if stubbed() {
		home = filepath.Join(run.Dir, "user")
		standIn(t, run, filepath.Join(home, ".agy-profiles", config.Account))
	} else if err := run.UseCLI("agy", program); err != nil {
		t.Fatal(err)
	}
	found, ok := run.Resolve("agy")
	if !ok || filepath.Dir(found) != run.BinDir {
		t.Fatalf("agy resolves to %q, outside the run", found)
	}
	if !stubbed() {
		resolved, err := filepath.EvalSymlinks(found)
		want, wantErr := filepath.EvalSymlinks(program)
		if err != nil || wantErr != nil || resolved != want {
			t.Fatalf("agy resolves to %q, not the configured program %q: %v %v", resolved, want, err, wantErr)
		}
	}
	run.Extra = append(run.Extra, "BEE_USER_HOME="+home, "agy="+found)
}

// standIn gives the stub a signed-in account and the answers a model gives to
// the journey's prompts, with its tool calls.
func standIn(t *testing.T, run *bee.Run, account string) {
	t.Helper()
	write := func(path, content string) {
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	write(filepath.Join(account, ".gemini/antigravity-cli/antigravity-oauth-token"), "fixture\n")

	notes := strings.NewReplacer(`"title":"Pantry"`, `"title":"Marker Notes"`, "PANTRY LIST", "MARKER NOTES",
		" in stock", " notes", "The pantry is empty", "No notes yet", "jar ", "note ").Replace(pantry(t, pantryDatabase))
	write(filepath.Join(run.Project, "notes.json"), notes)

	type object = map[string]any
	call := func(tool, arguments string) object { return object{"call": tool, "arguments": arguments} }
	say := func(when, answer string, do ...object) object { return object{"when": when, "say": answer, "do": do} }
	script, err := json.Marshal(object{"banner": "? for shortcuts", "rules": []object{
		say("Open a second agy session", "{last} PEER-DONE",
			call("profile", `{"operation":"list"}`),
			call("session_open", `{"spec":{"definition":"`+agyDefinition+`","profile":{"id":"$profile_id","revision":1},"workdir":{"root_ref":"bee.env:project_root","path":""}},"operation_key":"peer"}`),
			call("session_send", `{"session":"$session","input":"reply with the words PEER and PONG joined by a hyphen.","operation_key":"peer-hello"}`),
			call("session_await", `{"subject":"$work","timeout_ms":60000}`)),
		say("PEER and PONG", "PEER-PONG"),
		say("PONG and IDLE", "PONG-IDLE"),
		say("TOOLS and DONE", "TOOLS-DONE", call("capabilities", `{}`), call("session_list", `{}`)),
		say("MARK and ONE", "A lighthouse stands. MARK-ONE"),
		say("MARK and TWO", "MARK-TWO"),
		say("MARK and THREE", "MARK-THREE"),
		say("Its title is Marker Notes", "requested", object{"propose": []string{"notes.json", "pantry", "0.1.0"}}),
		say("to the word RESUMED", "IDLE-RESUMED"),
	}})
	if err != nil {
		t.Fatal(err)
	}
	write(filepath.Join(run.Project, ".e2e-stub.json"), string(script))
}
