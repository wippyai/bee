// SPDX-License-Identifier: MIT

package hive

import (
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"unicode"
	"unicode/utf8"
)

// maxNameRunes bounds a machine's name.
const maxNameRunes = 40

// ValidName reports whether name can name a machine: one trimmed line of up to
// maxNameRunes characters.
func ValidName(name string) bool {
	if name == "" || strings.TrimSpace(name) != name || utf8.RuneCountInString(name) > maxNameRunes {
		return false
	}
	for _, r := range name {
		if unicode.IsControl(r) {
			return false
		}
	}
	return true
}

// shortHostName is the first label of a host name, in lower case.
func shortHostName(host string) string {
	label, _, _ := strings.Cut(strings.TrimSpace(host), ".")
	label = strings.ToLower(label)
	if !ValidName(label) {
		return "machine"
	}
	return label
}

// hostName is the name a machine starts with: its host name.
func hostName() string {
	host, _ := os.Hostname()
	return shortHostName(host)
}

// uniqueName returns base, or base with the lowest suffix from -2 up that no
// machine in taken (machine id to name) already carries. Names compare
// without regard to case.
func uniqueName(base string, taken map[string]string) string {
	used := make(map[string]bool, len(taken))
	for _, name := range taken {
		used[strings.ToLower(name)] = true
	}
	name := base
	for n := 2; used[strings.ToLower(name)]; n++ {
		name = base + "-" + strconv.Itoa(n)
	}
	return name
}

// Rename gives this machine's hive record a new name. A machine of the hive
// already holding the name refuses it: those the record knows from joining and
// those in live, the names the running hive reports.
func Rename(dir, name string, live []string) error {
	if !ValidName(name) {
		return fmt.Errorf("bee hive rename: %q is not a name; use one line of up to %d characters", name, maxNameRunes)
	}
	hive, err := ReadHive(dir)
	if err != nil {
		return err
	}
	if hive == nil {
		return errors.New("bee hive rename: this machine has no hive; run bee hive init first")
	}
	for _, other := range hive.Machines {
		if strings.EqualFold(other, name) {
			return fmt.Errorf("bee hive rename: %q already names another machine of the hive", name)
		}
	}
	for _, other := range live {
		if strings.EqualFold(other, name) {
			return fmt.Errorf("bee hive rename: %q already names another machine of the hive", name)
		}
	}
	hive.Name = name
	return WriteHive(dir, *hive)
}

// otherMachines is machines without the machine with id self.
func otherMachines(machines map[string]string, self string) map[string]string {
	others := make(map[string]string, len(machines))
	for id, name := range machines {
		if id != self && ValidName(name) {
			others[id] = name
		}
	}
	return others
}
