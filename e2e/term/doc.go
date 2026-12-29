// Package term is a terminal that a test owns: a child process on a PTY whose
// output feeds the emulator of github.com/wippyai/tty, the one the runtime's
// PTY proxy uses, so the grid a test reads is the grid a terminal shows.
package term
