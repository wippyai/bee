// SPDX-License-Identifier: MIT

package yamlload

import (
	"bytes"
	"errors"
	"os"

	"go.yaml.in/yaml/v3"
)

// Node is a YAML node.
type Node = yaml.Node

// File reads one document and returns its root mapping.
func File(path string) (*Node, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return Parse(data)
}

// Parse returns the root node of one document with every alias expanded, so
// that an edit of one entry leaves the others as they read.
func Parse(data []byte) (*Node, error) {
	var document Node
	if err := yaml.Unmarshal(data, &document); err != nil {
		return nil, err
	}
	if len(document.Content) == 0 {
		return nil, errors.New("empty YAML document")
	}
	return expand(document.Content[0]), nil
}

func expand(node *Node) *Node {
	if node.Kind == yaml.AliasNode {
		return expand(Copy(node.Alias))
	}
	node.Anchor = ""
	// The encoder writes an omitted null as an empty string and refolds a folded
	// block with other line breaks; both take a spelling it keeps.
	switch {
	case node.Kind == yaml.ScalarNode && node.Tag == "!!null":
		node.Value = "null"
	case node.Style&yaml.FoldedStyle != 0:
		node.Style = yaml.DoubleQuotedStyle
	}
	for i, child := range node.Content {
		node.Content[i] = expand(child)
	}
	return node
}

// Value reads a node as ordered values.
func Value(node *Node) (any, error) { return convert(node) }

// Get returns the value of a mapping member, or nil.
func Get(node *Node, key string) *Node {
	if node == nil {
		return nil
	}
	if node.Kind != yaml.MappingNode {
		return nil
	}
	for i := 0; i+1 < len(node.Content); i += 2 {
		if node.Content[i].Value == key {
			return node.Content[i+1]
		}
	}
	return nil
}

// Text is the scalar value of a mapping member, or the empty string.
func Text(node *Node, key string) string {
	if member := Get(node, key); member != nil && member.Kind == yaml.ScalarNode {
		return member.Value
	}
	return ""
}

// Items lists the elements of a sequence.
func Items(node *Node) []*Node {
	if node == nil || node.Kind != yaml.SequenceNode {
		return nil
	}
	return node.Content
}

// New encodes a Go value as a node.
func New(value any) *Node {
	if node, ok := value.(*Node); ok {
		return node
	}
	var node Node
	if err := node.Encode(value); err != nil {
		panic(err)
	}
	return &node
}

// Set replaces a mapping member in place, or appends it.
func Set(node *Node, key string, value any) {
	for i := 0; i+1 < len(node.Content); i += 2 {
		if node.Content[i].Value == key {
			node.Content[i+1] = New(value)
			return
		}
	}
	node.Content = append(node.Content, New(key), New(value))
	node.Style &^= yaml.FlowStyle
}

// Delete removes a mapping member.
func Delete(node *Node, key string) {
	for i := 0; i+1 < len(node.Content); i += 2 {
		if node.Content[i].Value == key {
			node.Content = append(node.Content[:i], node.Content[i+2:]...)
			return
		}
	}
}

// Child returns the mapping member, creating an empty mapping when it is absent.
func Child(node *Node, key string) *Node {
	if found := Get(node, key); found != nil {
		return found
	}
	child := &Node{Kind: yaml.MappingNode, Tag: "!!map"}
	Set(node, key, child)
	return child
}

// Append adds an element to a sequence.
func Append(sequence *Node, value any) {
	sequence.Content = append(sequence.Content, New(value))
	sequence.Style &^= yaml.FlowStyle
}

// Copy duplicates a node and everything below it.
func Copy(node *Node) *Node {
	if node == nil {
		return nil
	}
	copied := *node
	copied.Content = nil
	for _, child := range node.Content {
		copied.Content = append(copied.Content, Copy(child))
	}
	return &copied
}

// Marshal writes a document.
func Marshal(value any) ([]byte, error) {
	var out bytes.Buffer
	encoder := yaml.NewEncoder(&out)
	encoder.SetIndent(2)
	if err := encoder.Encode(value); err != nil {
		return nil, err
	}
	if err := encoder.Close(); err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

// Write marshals a document into a file.
func Write(path string, value any) error {
	data, err := Marshal(value)
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}
