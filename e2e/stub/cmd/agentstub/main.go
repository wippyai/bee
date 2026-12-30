// Command agentstub is the stub agent CLI as a program of its own, for a
// container that holds no harness. The build links the help text of the CLI it
// is installed as, encoded in help.
package main

import (
	"encoding/base64"
	"fmt"
	"os"

	"github.com/wippyai/bee/e2e/stub"
)

var help string

func main() {
	text, err := base64.StdEncoding.DecodeString(help)
	if err != nil {
		fmt.Fprintln(os.Stderr, "agentstub: the help text of this build is unreadable:", err)
		os.Exit(1)
	}
	os.Exit(stub.Standalone(text))
}
