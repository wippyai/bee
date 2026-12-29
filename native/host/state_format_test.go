// SPDX-License-Identifier: MIT

package host

import (
	"database/sql"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func files(t *testing.T, dir string) map[string]string {
	t.Helper()
	found := map[string]string{}
	entries, err := os.ReadDir(dir)
	require.NoError(t, err)
	for _, entry := range entries {
		data, err := os.ReadFile(filepath.Join(dir, entry.Name()))
		require.NoError(t, err)
		found[entry.Name()] = string(data)
	}
	return found
}

// writtenState writes a state database whose writer row carries revision. The
// returned database stays open, so a write-ahead log holds the row.
func writtenState(t *testing.T, revision int, journal string) (string, *sql.DB) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "bee ?#state.db")
	db, err := sql.Open("sqlite3", sqliteURI(path, ""))
	require.NoError(t, err)
	t.Cleanup(func() { _ = db.Close() })
	_, err = db.Exec("PRAGMA journal_mode=" + journal)
	require.NoError(t, err)
	_, err = db.Exec("CREATE TABLE _migrations (id TEXT PRIMARY KEY, description TEXT)")
	require.NoError(t, err)
	description, err := json.Marshal(map[string]any{"version": "0.2.1-alpha.40", "format_revision": revision})
	require.NoError(t, err)
	_, err = db.Exec("INSERT INTO _migrations VALUES (?, ?)", StateWriterRow, string(description))
	require.NoError(t, err)
	return path, db
}

func TestCheckStateFormatReadsWithoutWriting(t *testing.T) {
	for name, c := range map[string]struct {
		revision int
		want     string
	}{
		"older":   {StateFormatRevision - 1, "was written by an older Bee, 0.2.1-alpha.40, whose state this Bee does not read. Start fresh with a new state folder or remove the old state database."},
		"current": {StateFormatRevision, ""},
		"newer":   {StateFormatRevision + 1, "was written by Bee 0.2.1-alpha.40 (schema format revision 8), which this Bee does not support. Install Bee containing schema format revision 8 or newer and open this folder again."},
	} {
		for _, journal := range []string{"wal", "delete"} {
			for _, closed := range []bool{true, false} {
				t.Run(name+"/"+journal, func(t *testing.T) {
					path, db := writtenState(t, c.revision, journal)
					if closed {
						require.NoError(t, db.Close())
					}
					before := files(t, filepath.Dir(path))
					err := CheckStateFormat(path)
					if c.want == "" {
						require.NoError(t, err)
					} else {
						folder, resolveErr := filepath.EvalSymlinks(filepath.Dir(path))
						require.NoError(t, resolveErr)
						require.EqualError(t, err, `Bee refuses to start: state in "`+folder+`" `+c.want)
					}
					require.Equal(t, before, files(t, filepath.Dir(path)))
				})
			}
		}
	}
}

func TestCheckStateFormatAcceptsAbsentAndUnwrittenState(t *testing.T) {
	dir := t.TempDir()
	require.NoError(t, CheckStateFormat(filepath.Join(dir, "absent", "bee.db")))
	empty := filepath.Join(dir, "bee.db")
	require.NoError(t, os.WriteFile(empty, nil, 0o600))
	require.NoError(t, CheckStateFormat(empty))
	require.Equal(t, map[string]string{"bee.db": ""}, files(t, dir))
}

func TestCheckStateFormatNamesUnreadableState(t *testing.T) {
	path := filepath.Join(t.TempDir(), "bee.db")
	require.NoError(t, os.WriteFile(path, []byte("not a database, and long enough to be read as one"), 0o600))
	require.ErrorContains(t, CheckStateFormat(path), "Cannot inspect Bee state in ")
}
