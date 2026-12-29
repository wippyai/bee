package term

import (
	"bytes"
	"errors"
	"fmt"
	"strings"
	"unicode"
	"unicode/utf8"

	"github.com/creack/pty"
	"github.com/wippyai/tty/input"
	"github.com/wippyai/tty/vt"
)

var keyAliases = map[string]string{
	"escape": "esc", "return": "enter", "pageup": "pgup", "pagedown": "pgdown", "del": "delete",
}

var modifiers = map[string]input.Mod{
	"ctrl": input.ModCtrl, "alt": input.ModAlt, "shift": input.ModShift, "super": input.ModSuper, "meta": input.ModMeta,
}

// ParseKey reads a key such as "a", "enter", "ctrl+q", "alt+shift+tab" or "f1".
func ParseKey(spec string) (input.Key, error) {
	var key input.Key
	parts := strings.Split(spec, "+")
	if strings.HasSuffix(spec, "++") || spec == "+" {
		parts = append(strings.Split(strings.TrimSuffix(spec, "+"), "+"), "+")
		parts = compact(parts)
	}
	base := parts[len(parts)-1]
	for _, name := range parts[:len(parts)-1] {
		mod, ok := modifiers[strings.ToLower(name)]
		if !ok {
			return key, fmt.Errorf("term: unknown modifier in key %q", spec)
		}
		key.Mod |= mod
	}
	if utf8.RuneCountInString(base) == 1 {
		r, _ := utf8.DecodeRuneInString(base)
		return runeKey(r, key.Mod), nil
	}
	name := strings.ToLower(base)
	if alias, ok := keyAliases[name]; ok {
		name = alias
	}
	code, ok := input.KeyCode(name)
	if !ok {
		return key, fmt.Errorf("term: unknown key %q", spec)
	}
	key.Code = code
	if code == input.KeySpace {
		key.Text = " "
	}
	return key, nil
}

func compact(parts []string) []string {
	out := parts[:0]
	for _, p := range parts {
		if p != "" {
			out = append(out, p)
		}
	}
	return out
}

func runeKey(r rune, mod input.Mod) input.Key {
	key := input.Key{Code: r, Mod: mod}
	if lower := unicode.ToLower(r); lower != r {
		key.Code, key.ShiftedCode = lower, r
		key.Mod |= input.ModShift
	}
	if key.Mod&(input.ModCtrl|input.ModAlt|input.ModSuper|input.ModMeta) == 0 {
		key.Text = string(r)
		if key.Mod&input.ModShift != 0 && key.ShiftedCode == 0 {
			key.ShiftedCode = unicode.ToUpper(r)
			key.Text = string(key.ShiftedCode)
		}
	}
	return key
}

// send encodes input with the emulator's negotiated modes and queues it. The
// mark is the frame current before any of it reaches the child.
func (t *Terminal) send(encode func(*vt.Terminal) error) (Mark, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	mark := t.markLocked()
	if t.ended {
		return mark, ErrExited
	}
	var encoded bytes.Buffer
	t.capture = &encoded
	err := encode(t.emu)
	t.capture = nil
	if err != nil {
		return mark, err
	}
	if encoded.Len() > 0 {
		t.out.push(encoded.Bytes())
	}
	return mark, nil
}

func stroke(emu *vt.Terminal, key input.Key) {
	emu.SendKey(input.KeyPressEvent(key))
	emu.SendKey(input.KeyReleaseEvent(key))
}

// Key presses the named keys in order.
func (t *Terminal) Key(specs ...string) (Mark, error) {
	keys := make([]input.Key, len(specs))
	for i, spec := range specs {
		key, err := ParseKey(spec)
		if err != nil {
			return Mark{}, err
		}
		keys[i] = key
	}
	return t.send(func(emu *vt.Terminal) error {
		for _, key := range keys {
			stroke(emu, key)
		}
		return nil
	})
}

// Type presses one key per rune of s, as a person typing it.
func (t *Terminal) Type(s string) (Mark, error) {
	return t.send(func(emu *vt.Terminal) error {
		for _, r := range s {
			switch r {
			case '\n':
				stroke(emu, input.Key{Code: input.KeyEnter})
			case '\t':
				stroke(emu, input.Key{Code: input.KeyTab})
			case ' ':
				stroke(emu, input.Key{Code: input.KeySpace, Text: " "})
			default:
				stroke(emu, runeKey(r, 0))
			}
		}
		return nil
	})
}

// Paste delivers s as one paste, bracketed when the application asks for it.
func (t *Terminal) Paste(s string) (Mark, error) {
	return t.send(func(emu *vt.Terminal) error {
		emu.SendPaste(s)
		return nil
	})
}

// ErrNoMouse reports pointer input while the application tracks no mouse.
var ErrNoMouse = errors.New("term: the application does not report the mouse")

// Button names a mouse button.
type Button = input.MouseButton

// The mouse buttons a test presses.
const (
	Left   = input.MouseLeft
	Middle = input.MouseMiddle
	Right  = input.MouseRight
)

func (t *Terminal) pointer(events ...input.Event) (Mark, error) {
	return t.send(func(emu *vt.Terminal) error {
		if emu.Modes().MouseTracking == vt.MouseOff {
			return ErrNoMouse
		}
		for _, ev := range events {
			emu.SendMouse(ev)
		}
		return nil
	})
}

// Click presses and releases button at p.
func (t *Terminal) Click(p Point, button Button) (Mark, error) {
	m := input.Mouse{X: p.X, Y: p.Y, Button: button}
	return t.pointer(input.MouseClickEvent(m), input.MouseReleaseEvent(m))
}

// Drag holds the left button from one cell to another through every cell of
// the straight path.
func (t *Terminal) Drag(from, to Point) (Mark, error) {
	events := []input.Event{input.MouseClickEvent{X: from.X, Y: from.Y, Button: Left}}
	steps := max(abs(to.X-from.X), abs(to.Y-from.Y), 1)
	for i := 1; i <= steps; i++ {
		events = append(events, input.MouseMotionEvent{X: from.X + (to.X-from.X)*i/steps, Y: from.Y + (to.Y-from.Y)*i/steps, Button: Left})
	}
	events = append(events, input.MouseReleaseEvent{X: to.X, Y: to.Y, Button: Left})
	return t.pointer(events...)
}

// Wheel turns the wheel at p: down for positive notches, up for negative.
func (t *Terminal) Wheel(p Point, notches int) (Mark, error) {
	button := input.MouseWheelDown
	if notches < 0 {
		button = input.MouseWheelUp
	}
	events := make([]input.Event, abs(notches))
	for i := range events {
		events[i] = input.MouseWheelEvent{X: p.X, Y: p.Y, Button: button}
	}
	return t.pointer(events...)
}

func abs(n int) int { return max(n, -n) }

// Resize changes the emulator and the PTY together, which signals the child.
// The mark follows the emulator's reflow, so a frame after it is the child's.
func (t *Terminal) Resize(size Size) (Mark, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.ended {
		return t.markLocked(), ErrExited
	}
	if size.Cols <= 0 || size.Rows <= 0 {
		return t.markLocked(), errors.New("term: a positive size is required")
	}
	t.emu.Resize(size.Cols, size.Rows)
	t.commit()
	mark := t.markLocked()
	if err := pty.Setsize(t.ptmx, &pty.Winsize{Cols: uint16(size.Cols), Rows: uint16(size.Rows)}); err != nil {
		return mark, fmt.Errorf("term: resize: %w", err)
	}
	return mark, nil
}
