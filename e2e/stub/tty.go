package stub

import (
	"os"

	"golang.org/x/sys/unix"
)

// quietControlEcho stops the terminal from spelling out the paste brackets it
// echoes.
func quietControlEcho() {
	fd := int(os.Stdin.Fd())
	if state, err := unix.IoctlGetTermios(fd, unix.TCGETS); err == nil {
		state.Lflag &^= unix.ECHOCTL
		_ = unix.IoctlSetTermios(fd, unix.TCSETS, state)
	}
}
