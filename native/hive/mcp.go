// SPDX-License-Identifier: MIT
package hive

import (
	"context"
	"errors"
	"os"
	"strings"

	app "github.com/wippyai/runtime/cmd/app"

	"github.com/wippyai/bee/native/mcpserve"
)

const (
	connectUsage = "usage: bee mcp connect [--name NAME] [--workspace ID]"
	serveUsage   = "usage: bee mcp serve --action ACTION; the token is read from " + mcpserve.TokenVariable
)

func connectArgs(args []string) (string, string, error) {
	if len(args) < 2 || args[0] != "mcp" || args[1] != "connect" || len(args)%2 != 0 {
		return "", "", errors.New(connectUsage)
	}
	name := "External MCP client"
	workspace := ""
	nameSet, workspaceSet := false, false
	for i := 2; i < len(args); i += 2 {
		switch args[i] {
		case "--name":
			if nameSet {
				return "", "", errors.New(connectUsage)
			}
			name, nameSet = args[i+1], true
		case "--workspace":
			if workspaceSet {
				return "", "", errors.New(connectUsage)
			}
			workspace, workspaceSet = args[i+1], true
		default:
			return "", "", errors.New(connectUsage)
		}
	}
	if len(name) == 0 || len(name) > 80 || strings.TrimSpace(name) == "" || strings.ContainsAny(name, "\r\n\t") {
		return "", "", errors.New(connectUsage + "; NAME is one line of at most 80 bytes")
	}
	for _, char := range name {
		if char < 32 || char == 127 {
			return "", "", errors.New("bee mcp connect: NAME contains a control character")
		}
	}
	if workspaceSet && (workspace == "" || len(workspace) > 160 || strings.ContainsFunc(workspace, func(r rune) bool {
		return !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("_:-.", r))
	})) {
		return "", "", errors.New("bee mcp connect: ID is a registered workspace id")
	}
	return name, workspace, nil
}

// serveAction returns the gateway action a bridge serves.
func serveAction(args []string) (string, error) {
	if len(args) != 4 || args[0] != "mcp" || args[1] != "serve" || args[2] != "--action" {
		return "", errors.New("bee mcp serve: " + serveUsage)
	}
	action := args[3]
	if action == "" || len(action) > 128 || strings.ContainsFunc(action, func(r rune) bool {
		return !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("_:-.", r))
	}) {
		return "", errors.New("bee mcp serve: ACTION is the id `bee mcp connect` printed")
	}
	return action, nil
}

// servePlan bridges this process's stdio to the gateway of the node that owns
// state. It boots no node: it reads the endpoint the node published.
func servePlan(state string, args []string) (app.Plan, error) {
	action, err := serveAction(args)
	if err != nil {
		return app.Plan{}, err
	}
	options := mcpserve.Options{
		State:   state,
		Action:  action,
		Token:   os.Getenv(mcpserve.TokenVariable),
		Running: func() (bool, error) { return app.Owned(state) },
	}
	return app.Plan{Run: func(ctx context.Context) error {
		return mcpserve.Serve(ctx, os.Stdin, os.Stdout, os.Stderr, options)
	}}, nil
}
