// SPDX-License-Identifier: MIT

package host

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net/url"
	"os"
	"path/filepath"
	"strings"

	_ "github.com/rqlite/go-sqlite3" // the runtime's SQLite driver
)

// The state format of this Bee. build/binary_identity.py reads both values into
// the pack, whose state guard records and compares them.
const (
	StateFormatRevision = 7
	StateWriterRow      = "bee.persist:state_writer"
)

// stateSidecars are the files SQLite keeps beside a database that hold rows the
// database file does not.
var stateSidecars = []string{"-wal", "-journal"}

// CheckStateFormat refuses a state database written in another format. It runs
// before the runtime opens the state and leaves its folder as it is.
func CheckStateFormat(database string) error {
	resolved, err := filepath.EvalSymlinks(database)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	folder := filepath.Dir(database)
	var version string
	var revision int
	if err == nil {
		folder = filepath.Dir(resolved)
		version, revision, err = stateWriter(resolved)
	}
	switch {
	case err != nil:
		return fmt.Errorf("Cannot inspect Bee state in %s: %w", folder, err)
	case version == "" || revision == StateFormatRevision:
		return nil
	case revision < StateFormatRevision:
		return fmt.Errorf(`Bee refuses to start: state in "%s" was written by an older Bee, %s, whose state this Bee does not read. Start fresh with a new state folder or remove the old state database.`, folder, version)
	default:
		return fmt.Errorf(`Bee refuses to start: state in "%s" was written by Bee %s (schema format revision %d), which this Bee does not support. Install Bee containing schema format revision %d or newer and open this folder again.`, folder, version, revision, revision)
	}
}

// stateWriter is the version and format revision the database records, or an
// empty version when no Bee has recorded one. A database with a sidecar is read
// from a private copy, since reading it in place writes to its folder.
func stateWriter(database string) (string, int, error) {
	options := "mode=ro&immutable=1"
	for _, suffix := range stateSidecars {
		info, err := os.Stat(database + suffix)
		if errors.Is(err, fs.ErrNotExist) || err == nil && info.Size() == 0 {
			continue
		}
		if err != nil {
			return "", 0, err
		}
		private, err := os.MkdirTemp("", "bee-state-")
		if err != nil {
			return "", 0, err
		}
		defer os.RemoveAll(private)
		if database, err = copyState(database, private); err != nil {
			return "", 0, err
		}
		options = ""
		break
	}
	db, err := sql.Open("sqlite3", sqliteURI(database, options))
	if err != nil {
		return "", 0, err
	}
	defer db.Close()
	var tables int
	if err := db.QueryRow("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '_migrations'").Scan(&tables); err != nil || tables == 0 {
		return "", 0, err
	}
	var description string
	err = db.QueryRow("SELECT description FROM _migrations WHERE id = ?", StateWriterRow).Scan(&description)
	if errors.Is(err, sql.ErrNoRows) {
		return "", 0, nil
	}
	if err != nil {
		return "", 0, err
	}
	// A writer row without a revision is of the first format.
	writer := struct {
		Version  string `json:"version"`
		Revision int    `json:"format_revision"`
	}{Revision: 1}
	if err := json.Unmarshal([]byte(description), &writer); err != nil || writer.Version == "" || writer.Revision < 1 {
		return "", 0, errors.New("invalid migration ledger writer")
	}
	return writer.Version, writer.Revision, nil
}

// copyState copies a database and its sidecars into dir.
func copyState(database, dir string) (string, error) {
	target := filepath.Join(dir, "state.db")
	for _, suffix := range append([]string{""}, stateSidecars...) {
		data, err := os.ReadFile(database + suffix)
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			return "", err
		}
		if err := os.WriteFile(target+suffix, data, 0o600); err != nil {
			return "", err
		}
	}
	return target, nil
}

// sqliteURI names a database file with the options SQLite opens it with.
func sqliteURI(path, options string) string {
	slashed := filepath.ToSlash(path)
	if !strings.HasPrefix(slashed, "/") {
		slashed = "/" + slashed
	}
	return (&url.URL{Scheme: "file", Path: slashed, RawQuery: options}).String()
}
