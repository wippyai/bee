// SPDX-License-Identifier: MIT

// Package yamlload reads YAML documents as ordered values, and edits them as
// nodes that keep every scalar as written.
package yamlload

import (
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strconv"

	"go.yaml.in/yaml/v3"

	"github.com/wippyai/bee/tools/internal/pyjson"
)

// Plain scalars resolve by YAML 1.1: yes, no, on and off are booleans, and a
// float carries a point.
var (
	decimal = regexp.MustCompile(`^[-+]?(0|[1-9][0-9]*)$`)
	pointed = regexp.MustCompile(`^[-+]?([0-9]+\.[0-9]*|\.[0-9]+)([eE][-+][0-9]+)?$`)
	// Numbers and dates whose 1.1 reading the pages have no use for.
	unread = regexp.MustCompile(`^([-+]?(0[0-7_]+|0b[0-1_]+|0x[0-9a-fA-F_]+|[1-9][0-9_]*(:[0-5]?[0-9])+(\.[0-9_]*)?|[1-9][0-9]*_[0-9_]*|\.(inf|Inf|INF))|\.(nan|NaN|NAN)|\d{4}-\d\d?-\d\d?([Tt ].*)?)$`)

	truths = []string{"yes", "Yes", "YES", "true", "True", "TRUE", "on", "On", "ON"}
	lies   = []string{"no", "No", "NO", "false", "False", "FALSE", "off", "Off", "OFF"}
	nulls  = []string{"", "~", "null", "Null", "NULL"}
)

// Load reads one document as ordered values.
func Load(data []byte) (any, error) {
	var document yaml.Node
	if err := yaml.Unmarshal(data, &document); err != nil {
		return nil, err
	}
	if len(document.Content) == 0 {
		return nil, nil
	}
	return convert(document.Content[0])
}

func convert(node *yaml.Node) (any, error) {
	switch node.Kind {
	case yaml.AliasNode:
		return convert(node.Alias)
	case yaml.SequenceNode:
		list := []any{}
		for _, item := range node.Content {
			value, err := convert(item)
			if err != nil {
				return nil, err
			}
			list = append(list, value)
		}
		return list, nil
	case yaml.MappingNode:
		object := pyjson.O()
		for i := 0; i+1 < len(node.Content); i += 2 {
			key, err := convert(node.Content[i])
			if err != nil {
				return nil, err
			}
			name, ok := key.(string)
			if !ok || name == "<<" {
				return nil, fmt.Errorf("line %d: the key is not a plain name", node.Content[i].Line)
			}
			value, err := convert(node.Content[i+1])
			if err != nil {
				return nil, err
			}
			object.Set(name, value)
		}
		return object, nil
	}
	if node.Style&(yaml.DoubleQuotedStyle|yaml.SingleQuotedStyle|yaml.LiteralStyle|yaml.FoldedStyle|yaml.TaggedStyle) != 0 {
		if node.Style&yaml.TaggedStyle != 0 && node.Tag != "!!str" {
			return nil, fmt.Errorf("line %d: unsupported tag %s", node.Line, node.Tag)
		}
		return node.Value, nil
	}
	text := node.Value
	switch {
	case slices.Contains(nulls, text):
		return nil, nil
	case slices.Contains(truths, text):
		return true, nil
	case slices.Contains(lies, text):
		return false, nil
	case decimal.MatchString(text):
		if text[0] == '+' {
			text = text[1:]
		}
		if text == "-0" {
			text = "0"
		}
		return json.Number(text), nil
	case pointed.MatchString(text):
		number, err := strconv.ParseFloat(text, 64)
		return number, err
	case unread.MatchString(text):
		return nil, errors.New("unsupported YAML 1.1 scalar " + strconv.Quote(text))
	}
	return text, nil
}
