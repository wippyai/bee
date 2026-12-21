// SPDX-License-Identifier: MIT

package hive

import "io"

const usage = `Bee: a persistent workspace your coding agents extend.

Usage:
  bee                   open this folder's desktop
  bee NAME [--account NAME] [--resume ID]  open an app by its command name (e.g. bee agy --account c --resume UUID)
  bee account login agy NAME [--no-browser]  sign in to an official isolated Antigravity account (e.g. a, b, c)
  bee account list [agy]  list configured Bee accounts and sign-in status
  bee account logout agy NAME  sign out of an isolated Bee account
  bee client [--node NAME] [--desktop ID]  display a running node's desktops (strictly ID when given)
  bee node              run this folder's node without a display
  bee hive init         join every bee on this machine into one hive
  bee hive invite       print a token that joins another machine to this hive
  bee hive join TOKEN   join this machine to the hive the token names
  bee hive rename NAME  name this machine in the hive; it starts as the host name
  bee gov revert OWNER  restore an installed application's previous version
  bee mcp connect [--name NAME] [--workspace ID]  pair an external MCP client through Needs you
  bee mcp serve --action ACTION  bridge an MCP client on stdio to this folder's node, token in BEE_MCP_TOKEN
  bee help              show this help
`

// Help writes the command overview.
func Help(out io.Writer) { _, _ = io.WriteString(out, usage) }

// isHelp reports whether args ask for the command overview.
func isHelp(args []string) bool {
	return len(args) == 1 && (args[0] == "help" || args[0] == "--help" || args[0] == "-h")
}
