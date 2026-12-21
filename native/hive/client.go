// SPDX-License-Identifier: MIT

package hive

import (
	"errors"
	"strings"
)

const clientUsage = "usage: bee client [--node NAME] [--desktop ID]"

type clientOptions struct {
	node    string
	desktop string
}

func isDesktopID(id string) bool {
	if id == "" || len(id) > 160 || strings.HasPrefix(id, "-") {
		return false
	}
	return !strings.ContainsFunc(id, func(r rune) bool {
		return !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || strings.ContainsRune("_:-.", r))
	})
}

func parseClientArgs(args []string) (clientOptions, error) {
	if len(args) == 0 || args[0] != clientCommand {
		return clientOptions{}, errors.New("bee client: " + clientUsage)
	}
	if len(args) == 1 {
		return clientOptions{}, nil
	}
	if len(args)%2 == 0 {
		return clientOptions{}, errors.New("bee client: " + clientUsage)
	}
	var options clientOptions
	nodeSet, desktopSet := false, false
	for i := 1; i < len(args); i += 2 {
		switch args[i] {
		case "--node":
			if nodeSet {
				return clientOptions{}, errors.New("bee client: duplicate --node; " + clientUsage)
			}
			options.node, nodeSet = args[i+1], true
		case "--desktop":
			if desktopSet {
				return clientOptions{}, errors.New("bee client: duplicate --desktop; " + clientUsage)
			}
			options.desktop, desktopSet = args[i+1], true
		default:
			return clientOptions{}, errors.New("bee client: " + clientUsage)
		}
	}
	if nodeSet && (!isNodeName(options.node) || strings.HasPrefix(options.node, clientTag)) {
		return clientOptions{}, errors.New("bee client: NAME must be a Hive node id")
	}
	if desktopSet && !isDesktopID(options.desktop) {
		return clientOptions{}, errors.New("bee client: ID must be a desktop id")
	}
	return options, nil
}
