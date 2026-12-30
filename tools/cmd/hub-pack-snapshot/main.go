// SPDX-License-Identifier: MIT

// Command hub-pack-snapshot writes the Hub inspection snapshot of a published
// pack to stdout. From tools/:
//
//	go run ./cmd/hub-pack-snapshot pack.wapp > ../tests/fixtures/hub/root_pack.json.gz
package main

import (
	"compress/gzip"
	"encoding/json"
	"io"
	"os"

	"github.com/wippyai/runtime/boot/deps/packentries"
	"github.com/wippyai/wapp"
)

// snapshot writes the entries of a pack as gzipped JSON, with data for the
// requirements, the dependencies and the binary identity.
func snapshot(pack io.ReaderAt, out io.Writer) error {
	reader, err := wapp.NewReader(pack)
	if err != nil {
		return err
	}
	entries, err := reader.GetEntries()
	if err != nil {
		return err
	}
	rows := make([]map[string]any, 0, len(entries))
	for _, entry := range entries {
		meta := entry.Meta
		if meta == nil {
			meta = map[string]any{}
		}
		var data any = map[string]any{}
		if entry.Kind == "ns.requirement" || entry.Kind == "ns.dependency" || entry.ID.String() == "bee.env.identity:binary_identity" {
			data = packentries.UnwrapPayloadData(entry.Data)
		}
		rows = append(rows, map[string]any{"id": entry.ID.String(), "kind": entry.Kind, "meta": meta, "data": data})
	}
	encoded, err := json.Marshal(rows)
	if err != nil {
		return err
	}
	writer := gzip.NewWriter(out)
	if _, err := writer.Write(encoded); err != nil {
		return err
	}
	return writer.Close()
}

func main() {
	f, err := os.Open(os.Args[1])
	if err != nil {
		panic(err)
	}
	defer f.Close()
	if err := snapshot(f, os.Stdout); err != nil {
		panic(err)
	}
}
