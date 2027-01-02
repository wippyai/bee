package stub

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
)

// The agy stub imitates what Bee observes of the real CLI. It reads the files
// Bee authors in its HOME (settings with the status line, the MCP server and
// the hooks), runs the status line command when its state changes, keeps a
// transcript and runs the hooks around a turn, and calls Bee's tools when a
// typed line asks it to:
//
//	tools                      list the tools offered
//	call TOOL JSON             call a tool; "$key" in JSON is the value of key
//	                           in an earlier answer
//	propose FILE OVERLAY VER   write FILE as the overlay's entries.json, freeze
//	                           it and ask for its delivery
//	busy                       report working until the line done
//	dialog                     ask a question of its own until a line answers
//	exit N                     exit with code N
type agy struct {
	home         string
	cwd          string
	out          io.Writer
	conversation string
	status       string
	hooks        map[string][]string
	server       string
	authorize    string
	steps        int
	brief        string
	calls        int
	known        map[string]string
	busy, asking bool
	script       script
}

type agySettings struct {
	StatusLine struct {
		Command string `json:"command"`
	} `json:"statusLine"`
	TrustedWorkspaces []string `json:"trustedWorkspaces"`
	Permissions       struct {
		Allow []string `json:"allow"`
	} `json:"permissions"`
}

func readJSON(path string, into any) bool {
	data, err := os.ReadFile(path)
	return err == nil && json.Unmarshal(data, into) == nil
}

func newAgy(args []string, out io.Writer) *agy {
	a := &agy{home: os.Getenv("HOME"), out: out, known: map[string]string{}, hooks: map[string][]string{}}
	a.cwd, _ = os.Getwd()
	for i, arg := range args {
		if i+1 >= len(args) {
			continue
		}
		switch arg {
		case "--conversation":
			a.conversation = args[i+1]
		case "--prompt-interactive":
			a.brief = args[i+1]
		}
	}
	if a.conversation == "" {
		var raw [16]byte
		_, _ = rand.Read(raw[:])
		a.conversation = fmt.Sprintf("%x-%x-%x-%x-%x", raw[:4], raw[4:6], raw[6:8], raw[8:10], raw[10:])
	}
	readJSON(filepath.Join(a.cwd, scriptFile), &a.script)
	var settings agySettings
	readJSON(filepath.Join(a.home, ".gemini/antigravity-cli/settings.json"), &settings)
	a.status = settings.StatusLine.Command
	var mcp struct {
		Servers map[string]struct {
			URL     string            `json:"serverUrl"`
			Headers map[string]string `json:"headers"`
		} `json:"mcpServers"`
	}
	if readJSON(filepath.Join(a.home, ".gemini/config/mcp_config.json"), &mcp) {
		a.server, a.authorize = mcp.Servers["bee"].URL, mcp.Servers["bee"].Headers["Authorization"]
	}
	var hooks map[string]map[string][]struct {
		Command string `json:"command"`
		Hooks   []struct {
			Command string `json:"command"`
		} `json:"hooks"`
	}
	if readJSON(filepath.Join(a.home, ".gemini/config/hooks.json"), &hooks) {
		for event, handlers := range hooks["bee"] {
			for _, handler := range handlers {
				if handler.Command != "" {
					a.hooks[event] = append(a.hooks[event], handler.Command)
				}
				for _, nested := range handler.Hooks {
					a.hooks[event] = append(a.hooks[event], nested.Command)
				}
			}
		}
	}
	trusted := "no"
	for _, folder := range settings.TrustedWorkspaces {
		if folder == a.cwd || strings.HasPrefix(a.cwd, folder+"/") {
			trusted = "yes"
		}
	}
	allowed := 0
	for _, entry := range settings.Permissions.Allow {
		if strings.HasPrefix(entry, "mcp(bee/") {
			allowed++
		}
	}
	fmt.Fprintf(out, "folder trusted: %s\nbee tools allowed: %d\nstatus line: %t\n", trusted, allowed, a.status != "")
	// The CLI loads a folder's project hooks once the folder is trusted.
	if _, err := os.Stat(filepath.Join(a.cwd, ".agents", "hooks.json")); err == nil && trusted == "yes" {
		fmt.Fprintln(out, "project hooks: .agents/hooks.json")
	}
	return a
}

// command feeds payload to a command Bee configured.
func (a *agy) command(command string, payload map[string]any) {
	raw, _ := json.Marshal(payload)
	cmd := exec.Command("/bin/sh", "-c", command)
	cmd.Stdin = bytes.NewReader(raw)
	if out, err := cmd.CombinedOutput(); err != nil {
		fmt.Fprintf(a.out, "bee command failed: %v: %s\n", err, out)
	}
}

func (a *agy) report(state string, confirmation bool) {
	if a.status == "" {
		return
	}
	a.command(a.status, map[string]any{"agent_state": state, "tool_confirmation_pending": confirmation, "product": "antigravity",
		"version": versions["agy"], "conversation_id": a.conversation, "session_id": a.conversation, "cwd": a.cwd,
		"workspace": map[string]any{"current_dir": a.cwd, "project_dir": a.cwd}})
}

func (a *agy) artifacts() string {
	return filepath.Join(a.home, ".gemini/antigravity-cli/brain", a.conversation)
}

func (a *agy) transcript() string {
	return filepath.Join(a.artifacts(), ".system_generated/logs/transcript_full.jsonl")
}

func (a *agy) record(source, kind, content string) {
	_ = os.MkdirAll(filepath.Dir(a.transcript()), 0o755)
	f, err := os.OpenFile(a.transcript(), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		fmt.Fprintln(a.out, err)
		return
	}
	defer f.Close()
	line, _ := json.Marshal(map[string]any{"step_index": a.steps, "source": source, "type": kind, "status": "DONE", "content": content})
	a.steps++
	fmt.Fprintf(f, "%s\n", line)
}

func (a *agy) hook(event string, extra map[string]any) {
	payload := map[string]any{"conversationId": a.conversation, "artifactDirectoryPath": a.artifacts(),
		"transcriptPath": a.transcript(), "workspacePaths": []string{a.cwd}, "initialNumSteps": a.steps}
	for name, value := range extra {
		payload[name] = value
	}
	for _, command := range a.hooks[event] {
		a.command(command, payload)
	}
}

// say shows a line and the prompt under it, in one write.
func (a *agy) say(text string) { fmt.Fprintf(a.out, "%s\n> ", text) }

// begin takes a prompt: the agent is working until the turn ends.
func (a *agy) begin(prompt string) {
	if a.steps == 0 {
		a.hook("SessionStart", nil)
	}
	a.report("working", false)
	before := a.steps
	a.record("USER_EXPLICIT", "USER_INPUT", "<USER_REQUEST>\n"+prompt+"\n</USER_REQUEST>")
	a.hook("PreInvocation", map[string]any{"invocationNum": 0, "initialNumSteps": before + 1})
}

// end answers the turn and returns to idle.
func (a *agy) end(reply string) {
	a.say(reply)
	a.record("MODEL", "PLANNER_RESPONSE", reply)
	a.hook("Stop", map[string]any{"fullyIdle": true, "error": ""})
	a.report("idle", false)
}

func (a *agy) turn(prompt string, answer func() string) {
	a.begin(prompt)
	a.end(answer())
}

// instruction is what a prompt asks for: a message Bee delivers asks what
// follows its heading.
func instruction(prompt string) string {
	if heading, rest, ok := strings.Cut(prompt, "\n"); ok && strings.HasPrefix(heading, "[Bee message ") {
		return rest
	}
	return prompt
}

func (a *agy) line(prompt string) (exit int, done bool) {
	line := instruction(prompt)
	word, rest, _ := strings.Cut(line, " ")
	scripted, isScripted := a.match(prompt)
	switch {
	case isScripted:
		a.turn(prompt, func() string { return a.perform(scripted) })
	case a.asking:
		a.asking = false
		a.report("working", false)
		a.end("agy stub answered: " + prompt)
	case a.busy && line == "done":
		a.busy = false
		a.end("agy stub is free")
	case line == "/exit":
		return 0, true
	case word == "exit":
		code, _ := strconv.Atoi(rest)
		return code, true
	case line == "busy":
		a.busy = true
		a.begin(prompt)
		a.say("agy stub busy")
	case line == "dialog":
		a.asking = true
		a.begin(prompt)
		a.say("agy stub asks: allow the command? (y/n)")
		a.report("tool_confirmation", true)
	case line == "tools":
		a.turn(prompt, a.tools)
	case word == "call":
		tool, arguments, _ := strings.Cut(rest, " ")
		a.turn(prompt, func() string { return a.call(tool, arguments) })
	case word == "propose":
		a.turn(prompt, func() string { return a.propose(strings.Fields(rest)) })
	case strings.Count(line, "\n") > 1:
		a.turn(prompt, func() string { return Pasted("agy", line) })
	default:
		a.turn(prompt, func() string { return Reply("agy", prompt) })
	}
	return 0, false
}

// The stub asks for bracketed paste as the real TUI does, so that a message of
// several lines is one prompt.
const (
	pasteOn    = "\x1b[?2004h"
	pasteBegin = "\x1b[200~"
	pasteEnd   = "\x1b[201~"
)

func (a *agy) run(in io.Reader) int {
	quietControlEcho()
	a.report("initializing", false)
	fmt.Fprint(a.out, pasteOn)
	if a.script.Banner != "" {
		fmt.Fprintln(a.out, a.script.Banner)
	}
	// A brief is the first prompt of the conversation.
	if a.brief != "" {
		fmt.Fprintln(a.out, Ready("agy"))
		fmt.Fprintln(a.out, "> "+a.brief)
		a.line(a.brief)
	} else {
		a.say(Ready("agy"))
		a.report("idle", false)
	}
	lines := bufio.NewScanner(in)
	lines.Buffer(make([]byte, 64<<10), 4<<20)
	var pasted []string
	pasting := false
	for lines.Scan() {
		line := lines.Text()
		if rest, ok := strings.CutPrefix(line, pasteBegin); ok {
			line, pasting, pasted = rest, true, nil
		}
		if pasting {
			last, ended := strings.CutSuffix(line, pasteEnd)
			pasted = append(pasted, last)
			if !ended {
				continue
			}
			line, pasting = strings.Join(pasted, "\n"), false
		}
		if line = strings.TrimSpace(line); line != "" {
			if code, done := a.line(line); done {
				return code
			}
		}
	}
	return 0
}

// request is one JSON-RPC request to the MCP server Bee configured.
func (a *agy) request(method string, params any) (json.RawMessage, error) {
	if a.server == "" {
		return nil, errors.New("no MCP server is configured")
	}
	a.calls++
	body, err := json.Marshal(map[string]any{"jsonrpc": "2.0", "id": a.calls, "method": method, "params": params})
	if err != nil {
		return nil, err
	}
	request, err := http.NewRequest(http.MethodPost, a.server, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", a.authorize)
	request.Header.Set("Content-Type", "application/json")
	request.Header.Set("Accept", "application/json, text/event-stream")
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	data, err := io.ReadAll(response.Body)
	if err != nil {
		return nil, err
	}
	if strings.HasPrefix(response.Header.Get("Content-Type"), "text/event-stream") {
		var event []byte
		for _, line := range bytes.Split(data, []byte("\n")) {
			if rest, ok := bytes.CutPrefix(bytes.TrimRight(line, "\r"), []byte("data:")); ok {
				event = append(event, bytes.TrimSpace(rest)...)
			}
		}
		data = event
	}
	var reply struct {
		Result json.RawMessage `json:"result"`
		Error  *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(data, &reply); err != nil {
		return nil, fmt.Errorf("status %d: %w", response.StatusCode, err)
	}
	if reply.Error != nil {
		return nil, errors.New(reply.Error.Message)
	}
	return reply.Result, nil
}

func (a *agy) tools() string {
	raw, err := a.request("tools/list", map[string]any{})
	if err != nil {
		return "tools failed: " + err.Error()
	}
	var listed struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
	}
	_ = json.Unmarshal(raw, &listed)
	names := make([]string, len(listed.Tools))
	for i, tool := range listed.Tools {
		names[i] = tool.Name
	}
	return "tools: " + strings.Join(names, " ")
}

// remember keeps the text values of an answer under their keys.
func (a *agy) remember(value any) {
	switch v := value.(type) {
	case map[string]any:
		for key, child := range v {
			if text, ok := child.(string); ok {
				a.known[key] = text
			}
			if number, ok := child.(float64); ok {
				a.known[key] = strconv.FormatFloat(number, 'f', -1, 64)
			}
			a.remember(child)
		}
	case []any:
		for _, child := range v {
			a.remember(child)
		}
	}
}

// invoke calls a tool and returns its answer's value or its failure.
func (a *agy) invoke(tool string, arguments map[string]any) (map[string]any, error) {
	raw, err := a.request("tools/call", map[string]any{"name": tool, "arguments": arguments})
	if err != nil {
		return nil, err
	}
	var answer struct {
		Content []struct {
			Text string `json:"text"`
		} `json:"content"`
		IsError bool `json:"isError"`
	}
	if err := json.Unmarshal(raw, &answer); err != nil {
		return nil, err
	}
	var text strings.Builder
	for _, content := range answer.Content {
		text.WriteString(content.Text)
	}
	var value map[string]any
	_ = json.Unmarshal([]byte(text.String()), &value)
	if answer.IsError || value["ok"] == false {
		return value, errors.New(text.String())
	}
	a.remember(value)
	return value, nil
}

// shown bounds an answer to what a screen reads.
const shown = 400

func clip(s string) string {
	if r := []rune(s); len(r) > shown {
		return string(r[:shown]) + "..."
	}
	return s
}

func (a *agy) call(tool, arguments string) string {
	for key, value := range a.known {
		arguments = strings.ReplaceAll(arguments, `"$`+key+`"`, strconv.Quote(value))
	}
	parsed := map[string]any{}
	if strings.TrimSpace(arguments) != "" {
		if err := json.Unmarshal([]byte(arguments), &parsed); err != nil {
			return tool + " failed: " + err.Error()
		}
	}
	value, err := a.invoke(tool, parsed)
	if err != nil {
		return clip(tool + " failed: " + err.Error())
	}
	raw, _ := json.Marshal(value)
	return clip(tool + " ok: " + string(raw))
}

func (a *agy) propose(fields []string) string {
	if len(fields) != 3 {
		return "propose takes FILE OVERLAY VERSION"
	}
	entries, err := os.ReadFile(fields[0])
	if err != nil {
		return "propose failed: " + err.Error()
	}
	overlay, version := fields[1], fields[2]
	var revision float64
	var digest string
	step := func(operation string, more map[string]any) error {
		arguments := map[string]any{"operation": operation, "overlay_id": overlay, "expected_revision": revision,
			"idempotency_key": overlay + "-" + version + "-" + operation}
		for name, value := range more {
			arguments[name] = value
		}
		value, err := a.invoke("overlay", arguments)
		if err != nil {
			return err
		}
		if inner, ok := value["value"].(map[string]any); ok {
			value = inner
		}
		revision, _ = value["revision"].(float64)
		digest, _ = value["digest"].(string)
		return nil
	}
	for _, next := range []func() error{
		func() error { return step("create", nil) },
		func() error { return step("put", map[string]any{"path": "entries.json", "content": string(entries)}) },
		func() error { return step("freeze", nil) },
	} {
		if err := next(); err != nil {
			return clip("propose failed: " + err.Error())
		}
	}
	if _, err := a.invoke("delivery", map[string]any{"operation": "request", "source_overlay_id": overlay, "version": version,
		"snapshot_digest": digest}); err != nil {
		return clip("propose failed: " + err.Error())
	}
	return "proposed " + overlay + " " + version
}
