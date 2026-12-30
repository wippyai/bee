// SPDX-License-Identifier: MIT

// Package pyjson reads JSON with its member order and writes it in the layout
// of the repository's committed JSON files.
package pyjson

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
	"unicode/utf16"
)

// Object is a JSON object that keeps the order of its members.
type Object struct {
	keys   []string
	values map[string]any
}

// O builds an object from alternating names and values.
func O(pairs ...any) *Object {
	object := &Object{values: map[string]any{}}
	for i := 0; i+1 < len(pairs); i += 2 {
		object.Set(pairs[i].(string), pairs[i+1])
	}
	return object
}

// Set adds a member, or replaces its value in place.
func (o *Object) Set(key string, value any) {
	if _, present := o.values[key]; !present {
		o.keys = append(o.keys, key)
	}
	o.values[key] = value
}

// Get returns a member and whether the object holds it.
func (o *Object) Get(key string) (any, bool) {
	if o == nil {
		return nil, false
	}
	value, present := o.values[key]
	return value, present
}

// Keys lists the member names in order.
func (o *Object) Keys() []string {
	if o == nil {
		return nil
	}
	return o.keys
}

// Clone copies the object and everything below it.
func Clone(value any) any {
	switch v := value.(type) {
	case *Object:
		out := O()
		for _, key := range v.keys {
			out.Set(key, Clone(v.values[key]))
		}
		return out
	case []any:
		out := make([]any, len(v))
		for i, item := range v {
			out[i] = Clone(item)
		}
		return out
	}
	return value
}

// Equal compares two values; member order of objects does not count.
func Equal(a, b any) bool {
	switch x := a.(type) {
	case *Object:
		y, ok := b.(*Object)
		if !ok || len(x.Keys()) != len(y.Keys()) {
			return false
		}
		for _, key := range x.Keys() {
			other, present := y.Get(key)
			if !present || !Equal(x.values[key], other) {
				return false
			}
		}
		return true
	case []any:
		y, ok := b.([]any)
		return ok && slices.EqualFunc(x, y, Equal)
	case json.Number, int:
		switch b.(type) {
		case json.Number, int:
			return fmt.Sprint(x) == fmt.Sprint(b)
		}
		return false
	}
	return a == b
}

// Decode parses one JSON value. Objects become *Object, numbers json.Number.
func Decode(data []byte) (any, error) {
	decoder := json.NewDecoder(strings.NewReader(string(data)))
	decoder.UseNumber()
	value, err := decode(decoder)
	if err != nil {
		return nil, err
	}
	if _, err := decoder.Token(); err != io.EOF {
		return nil, errors.New("extra data after the JSON value")
	}
	return value, nil
}

func decode(decoder *json.Decoder) (any, error) {
	token, err := decoder.Token()
	if err != nil {
		if err == io.EOF {
			err = io.ErrUnexpectedEOF
		}
		return nil, err
	}
	switch token {
	case json.Delim('{'):
		object := O()
		for decoder.More() {
			key, err := decoder.Token()
			if err != nil {
				return nil, err
			}
			value, err := decode(decoder)
			if err != nil {
				return nil, err
			}
			object.Set(key.(string), value)
		}
		_, err = decoder.Token()
		return object, err
	case json.Delim('['):
		list := []any{}
		for decoder.More() {
			value, err := decode(decoder)
			if err != nil {
				return nil, err
			}
			list = append(list, value)
		}
		_, err = decoder.Token()
		return list, err
	}
	return token, nil
}

// Format selects a layout. Without Indent the value is one line with a space
// after each separator. Unicode leaves characters beyond ASCII unescaped.
type Format struct {
	Indent   int
	SortKeys bool
	Unicode  bool
	// Compact leaves no space after a separator.
	Compact bool
}

// Dump encodes a value built of *Object, []any, []string, string, bool,
// json.Number, int, float64 and nil.
func Dump(value any, format Format) string {
	var out strings.Builder
	format.write(&out, value, 0)
	return out.String()
}

func (f Format) write(out *strings.Builder, value any, depth int) {
	switch v := value.(type) {
	case nil:
		out.WriteString("null")
	case bool:
		out.WriteString(strconv.FormatBool(v))
	case int:
		out.WriteString(strconv.Itoa(v))
	case float64:
		out.WriteString(float(v))
	case json.Number:
		if text := v.String(); strings.ContainsAny(text, ".eE") {
			number, _ := v.Float64()
			out.WriteString(float(number))
		} else {
			out.WriteString(text)
		}
	case string:
		f.quote(out, v)
	case []string:
		list := make([]any, len(v))
		for i, item := range v {
			list[i] = item
		}
		f.write(out, list, depth)
	case []any:
		f.sequence(out, depth, '[', ']', len(v), func(i int) { f.write(out, v[i], depth+1) })
	case *Object:
		keys := v.keys
		if f.SortKeys {
			keys = slices.Sorted(slices.Values(keys))
		}
		f.sequence(out, depth, '{', '}', len(keys), func(i int) {
			f.quote(out, keys[i])
			out.WriteByte(':')
			if !f.Compact {
				out.WriteByte(' ')
			}
			f.write(out, v.values[keys[i]], depth+1)
		})
	default:
		panic(fmt.Sprintf("pyjson: %T is not a JSON value", value))
	}
}

func (f Format) sequence(out *strings.Builder, depth int, open, close byte, count int, item func(int)) {
	out.WriteByte(open)
	for i := range count {
		if i > 0 {
			out.WriteByte(',')
			if f.Indent == 0 && !f.Compact {
				out.WriteByte(' ')
			}
		}
		if f.Indent > 0 {
			out.WriteString("\n" + strings.Repeat(" ", f.Indent*(depth+1)))
		}
		item(i)
	}
	if f.Indent > 0 && count > 0 {
		out.WriteString("\n" + strings.Repeat(" ", f.Indent*depth))
	}
	out.WriteByte(close)
}

func float(number float64) string {
	format := byte('f')
	if text := strconv.FormatFloat(number, 'e', -1, 64); number != 0 {
		exponent, _ := strconv.Atoi(text[strings.IndexByte(text, 'e')+1:])
		if exponent < -4 || exponent >= 16 {
			format = 'e'
		}
	}
	text := strconv.FormatFloat(number, format, -1, 64)
	if format == 'f' && !strings.Contains(text, ".") {
		text += ".0"
	}
	return text
}

func (f Format) quote(out *strings.Builder, text string) {
	out.WriteByte('"')
	for _, r := range text {
		switch r {
		case '"', '\\':
			out.WriteByte('\\')
			out.WriteRune(r)
		case '\b':
			out.WriteString(`\b`)
		case '\f':
			out.WriteString(`\f`)
		case '\n':
			out.WriteString(`\n`)
		case '\r':
			out.WriteString(`\r`)
		case '\t':
			out.WriteString(`\t`)
		default:
			switch {
			case r < 0x20 || (!f.Unicode && r >= 0x7f && r <= 0xffff):
				fmt.Fprintf(out, `\u%04x`, r)
			case !f.Unicode && r > 0xffff:
				high, low := utf16.EncodeRune(r)
				fmt.Fprintf(out, `\u%04x\u%04x`, high, low)
			default:
				out.WriteRune(r)
			}
		}
	}
	out.WriteByte('"')
}
