// SPDX-License-Identifier: MIT

// Package pin writes the release pins of wippy.build.json and wippy.yaml.
package pin

import (
	"errors"
	"os"
	"strings"

	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
)

const manifestFile = "wippy.build.json"

func readManifest(path string) (*pyjson.Object, string, error) {
	text, err := pytext.ReadText(path)
	if err != nil {
		return nil, "", err
	}
	value, err := pyjson.Decode([]byte(text))
	if err != nil {
		return nil, "", err
	}
	manifest, ok := value.(*pyjson.Object)
	if !ok {
		return nil, "", errors.New(path + " is not a JSON object")
	}
	return manifest, text, nil
}

// rewrite writes the manifest and keeps the final newline of the text it was read from.
func rewrite(path string, manifest *pyjson.Object, text string) error {
	content := pyjson.Dump(manifest, pyjson.Format{Indent: 2})
	if strings.HasSuffix(text, "\n") {
		content += "\n"
	}
	return os.WriteFile(path, []byte(content), 0o644)
}

func object(parent *pyjson.Object, key string) (*pyjson.Object, error) {
	value, _ := parent.Get(key)
	child, ok := value.(*pyjson.Object)
	if !ok {
		return nil, errors.New("manifest has no " + key + " object")
	}
	return child, nil
}

func objects(parent *pyjson.Object, key string) ([]*pyjson.Object, error) {
	value, _ := parent.Get(key)
	list, ok := value.([]any)
	if !ok {
		return nil, errors.New("manifest has no " + key + " list")
	}
	out := make([]*pyjson.Object, len(list))
	for i, item := range list {
		if out[i], ok = item.(*pyjson.Object); !ok {
			return nil, errors.New("manifest " + key + " holds a non-object")
		}
	}
	return out, nil
}
