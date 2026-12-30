package journeys

import (
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/ui"
)

// An outside MCP client pairs through `bee mcp connect`, is approved in Needs
// you, works with what it was granted, and loses it when the person revokes it.
func TestExternalClient(t *testing.T) {
	j := start(t, "external-client")
	j.hive(t)
	d := j.display(t, bootSize)
	client := j.client(t, d, "e2e-client")

	tools, err := client.Tools(deadline(t))
	if err == nil && (!slices.Contains(tools, "docs") || slices.Contains(tools, "overlay")) {
		err = errors.New("a new client is offered " + strings.Join(tools, ", "))
	}
	j.check(t, d, "the client reads and cannot author", d.Screen(), err)
	read := j.call(t, d, client, "docs", map[string]any{"operation": "read", "id": "docs/external_mcp"})
	if content, _ := read["content"].(string); !strings.Contains(content, "# External MCP clients") {
		t.Errorf("docs answers %q", content)
	}

	j.openApp(t, d, "Agents", "SESSIONS")
	listed := j.do(t, d, "M lists the MCP clients", key(d, "m"), ui.WindowShows("MCP clients", "›e2e-client", "connected"))
	var counted error
	if !listed.Contains("1 client") || listed.Contains("1 clients") {
		counted = errors.New("one client is not counted as \"1 client\"")
	}
	j.expect(t, "one client is counted in the singular", listed, counted)
	j.do(t, d, "X asks to revoke", key(d, "x"), ui.WindowShows("MCP clients", "Revoke e2e-client? Enter confirms"))
	j.do(t, d, "revoke", key(d, "enter"), ui.WindowShows("MCP clients", "revoked"))

	_, err = client.Call(deadline(t), "docs", map[string]any{"operation": "read", "id": "docs/external_mcp"})
	switch {
	case err == nil:
		err = errors.New("a revoked client still calls tools")
	case strings.Contains(err.Error(), "revoked"):
		err = nil
	}
	j.check(t, d, "the revoked client is refused", d.Screen(), err)
}

// traitID is the id of the trait titled title in the workspace's catalog.
func (j *journey) traitID(t *testing.T, d *bee.Display, c *bee.Client, title string) string {
	t.Helper()
	read := j.call(t, d, c, "session", map[string]any{"operation": "read"})
	var found string
	var walk func(any)
	walk = func(value any) {
		switch v := value.(type) {
		case map[string]any:
			if id, ok := v["id"].(string); ok && v["title"] == title {
				found = id
			}
			for _, child := range v {
				walk(child)
			}
		case []any:
			for _, child := range v {
				walk(child)
			}
		}
	}
	walk(read)
	if found == "" {
		raw, _ := json.Marshal(read)
		j.check(t, d, "find the trait "+title, d.Screen(), fmt.Errorf("session read lists no trait %q: %s", title, raw))
	}
	return found
}

// jsonValue is the value the JSON text names.
func jsonValue(t *testing.T, text string) any {
	t.Helper()
	var value any
	if err := json.Unmarshal([]byte(text), &value); err != nil {
		t.Fatal(err)
	}
	return value
}
