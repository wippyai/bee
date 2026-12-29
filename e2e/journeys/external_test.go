package journeys

import (
	"errors"
	"slices"
	"strings"
	"testing"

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
