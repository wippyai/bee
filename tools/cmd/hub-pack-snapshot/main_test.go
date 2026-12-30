package main

import (
	"bytes"
	"compress/gzip"
	"io"
	"testing"

	"github.com/wippyai/wapp"
)

func TestSnapshotCarriesDataOnlyForLinkingEntries(t *testing.T) {
	var pack bytes.Buffer
	err := wapp.NewWriter().PackEntries(wapp.Metadata{}, []wapp.Entry{
		{ID: wapp.NewID("app", "dependency"), Kind: "ns.dependency", Data: map[string]any{"component": "bee/drivers"}},
		{ID: wapp.NewID("app", "library"), Kind: "library.lua", Data: map[string]any{"source": "return 1"}},
	}, &pack)
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := snapshot(bytes.NewReader(pack.Bytes()), &out); err != nil {
		t.Fatal(err)
	}
	reader, err := gzip.NewReader(&out)
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(reader)
	if err != nil {
		t.Fatal(err)
	}
	want := `[{"data":{"component":"bee/drivers"},"id":"app:dependency","kind":"ns.dependency","meta":{}},` +
		`{"data":{},"id":"app:library","kind":"library.lua","meta":{}}]`
	if string(got) != want {
		t.Fatalf("%s", got)
	}
}
