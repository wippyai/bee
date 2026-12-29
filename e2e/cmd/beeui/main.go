// Command beeui drives one Bee display step by step, for a person or an agent.
//
//	beeui start --bee PATH [--dir D] [--size CxR] [--hive]   prints the session directory
//	beeui -s DIR key KEY...
//	beeui -s DIR type TEXT
//	beeui -s DIR paste TEXT
//	beeui -s DIR click X Y [--right]
//	beeui -s DIR click --text T [--right]
//	beeui -s DIR resize CxR
//	beeui -s DIR wait --text T [--gone] [--new] [--timeout D]
//	beeui -s DIR shot [--crop x,y,w,h] [--grid] [--annotate]
//	beeui -s DIR diff BEFORE.json AFTER.json
//	beeui -s DIR screen
//	beeui -s DIR pair NAME           an outside MCP client asks to pair (--hive)
//	beeui -s DIR tools               after the approval, list the client's tools
//	beeui -s DIR call TOOL [JSON]    call a tool as the paired client
//	beeui -s DIR stop
//
// wait --new requires the condition to come to hold after the last input, so
// that what was already on screen does not pass. The session directory may also
// be named by BEEUI_SESSION.
package main

import (
	"bufio"
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/wippyai/bee/e2e/bee"
	"github.com/wippyai/bee/e2e/stub"
	"github.com/wippyai/bee/e2e/term"
	"github.com/wippyai/bee/e2e/ui"
)

const socket = "s.sock"

type request struct {
	Command string   `json:"command"`
	Args    []string `json:"args"`
}

type response struct {
	Output string `json:"output"`
	Error  string `json:"error,omitempty"`
}

func main() {
	stub.Dispatch()
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "beeui:", err)
		os.Exit(1)
	}
}

func run(args []string) error {
	global := flag.NewFlagSet("beeui", flag.ContinueOnError)
	session := global.String("s", os.Getenv("BEEUI_SESSION"), "session directory")
	if err := global.Parse(args); err != nil {
		return err
	}
	args = global.Args()
	if len(args) == 0 {
		return errors.New("name a command: start, key, type, paste, click, resize, wait, shot, screen diff or stop")
	}
	switch args[0] {
	case "start":
		return start(args[1:])
	case "serve":
		return serve(args[1:])
	}
	if *session == "" {
		return errors.New("name the session with -s or BEEUI_SESSION")
	}
	if err := os.Chdir(*session); err != nil {
		return err
	}
	conn, err := net.Dial("unix", socket)
	if err != nil {
		return fmt.Errorf("no session in %s: %w", *session, err)
	}
	defer conn.Close()
	if err := json.NewEncoder(conn).Encode(request{Command: args[0], Args: args[1:]}); err != nil {
		return err
	}
	var reply response
	if err := json.NewDecoder(conn).Decode(&reply); err != nil {
		return err
	}
	if reply.Output != "" {
		fmt.Println(reply.Output)
	}
	if reply.Error != "" {
		return errors.New(reply.Error)
	}
	return nil
}

// start runs the session server detached and returns once it is listening.
func start(args []string) error {
	self, err := os.Executable()
	if err != nil {
		return err
	}
	ready, writer, err := os.Pipe()
	if err != nil {
		return err
	}
	defer ready.Close()
	server := exec.Command(self, append([]string{"serve"}, args...)...)
	server.Stdout, server.Stderr = writer, writer
	server.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := server.Start(); err != nil {
		return err
	}
	writer.Close()
	line, err := bufio.NewReader(ready).ReadString('\n')
	line = strings.TrimSpace(line)
	if dir, ok := strings.CutPrefix(line, "session "); ok {
		fmt.Println(dir)
		return server.Process.Release()
	}
	rest, _ := io.ReadAll(ready)
	_ = server.Wait()
	return fmt.Errorf("the session did not start: %s%s%v", line, rest, err)
}

func parseSize(s string) (term.Size, error) {
	cols, rows, ok := strings.Cut(s, "x")
	c, errC := strconv.Atoi(cols)
	r, errR := strconv.Atoi(rows)
	if !ok || errC != nil || errR != nil || c <= 0 || r <= 0 {
		return term.Size{}, fmt.Errorf("size %q is not COLSxROWS", s)
	}
	return term.Size{Cols: c, Rows: r}, nil
}

type session struct {
	run     *bee.Run
	display *bee.Display
	// sent is the mark of the last input.
	sent    term.Mark
	pairing *bee.Pairing
	client  *bee.Client
}

func serve(args []string) error {
	flags := flag.NewFlagSet("serve", flag.ContinueOnError)
	binary := flags.String("bee", os.Getenv("BEE"), "Bee binary")
	dir := flags.String("dir", "", "parent of the session directory")
	size := flags.String("size", "150x42", "terminal size")
	hive := flags.Bool("hive", false, "create the folder's hive, which outside clients need")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *binary == "" {
		return errors.New("name the Bee binary with --bee")
	}
	parsed, err := parseSize(*size)
	if err != nil {
		return err
	}
	if err := bee.Isolate(*binary); err != nil {
		return err
	}
	r, err := bee.NewRun(*dir, "beeui", cmp.Or(os.Getenv("BEE"), *binary))
	if err != nil {
		return err
	}
	if err := r.Login(); err != nil {
		return err
	}
	if err := os.Chdir(r.Dir); err != nil {
		return err
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return err
	}
	defer listener.Close()
	if *hive {
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		if err := r.HiveInit(ctx); err != nil {
			return err
		}
	}
	display, err := r.Display(parsed)
	if err != nil {
		return err
	}
	s := &session{run: r, display: display, sent: display.Mark()}
	fmt.Println("session", bee.HostPath(r.Dir))
	for {
		conn, err := listener.Accept()
		if err != nil {
			return err
		}
		var q request
		if err := json.NewDecoder(conn).Decode(&q); err != nil {
			conn.Close()
			continue
		}
		var reply response
		reply.Output, err = s.handle(q)
		if err != nil {
			reply.Error = term.Redact(err.Error())
		}
		_ = json.NewEncoder(conn).Encode(reply)
		conn.Close()
		if q.Command == "stop" {
			return nil
		}
	}
}

// input keeps the mark of an input that was sent.
func (s *session) input(mark term.Mark, err error) (string, error) {
	if err == nil {
		s.sent = mark
	}
	return "", err
}

func (s *session) handle(q request) (string, error) {
	d := s.display
	flags := flag.NewFlagSet(q.Command, flag.ContinueOnError)
	flags.SetOutput(io.Discard)
	switch q.Command {
	case "key":
		return s.input(d.Key(q.Args...))
	case "type":
		return s.input(d.Type(strings.Join(q.Args, " ")))
	case "paste":
		return s.input(d.Paste(strings.Join(q.Args, " ")))
	case "click":
		label := flags.String("text", "", "click the first occurrence of this text")
		right := flags.Bool("right", false, "press the right button")
		// Coordinates precede the flags.
		var coords []string
		rest := q.Args
		for len(rest) > 0 && !strings.HasPrefix(rest[0], "-") {
			coords, rest = append(coords, rest[0]), rest[1:]
		}
		if err := flags.Parse(rest); err != nil {
			return "", err
		}
		var at term.Point
		switch {
		case *label != "":
			found := d.Screen().Find(*label)
			if len(found) == 0 {
				return "", fmt.Errorf("%q is not on screen", *label)
			}
			at = found[0]
		case len(coords) == 2:
			x, errX := strconv.Atoi(coords[0])
			y, errY := strconv.Atoi(coords[1])
			if errX != nil || errY != nil {
				return "", errors.New("click takes cell coordinates X Y")
			}
			at = term.Point{X: x, Y: y}
		default:
			return "", errors.New("click takes X Y or --text T")
		}
		button := term.Left
		if *right {
			button = term.Right
		}
		return s.input(d.Click(at, button))
	case "resize":
		if len(q.Args) != 1 {
			return "", errors.New("resize takes CxR")
		}
		size, err := parseSize(q.Args[0])
		if err != nil {
			return "", err
		}
		return s.input(d.Resize(size))
	case "wait":
		text := flags.String("text", "", "text to wait for")
		gone := flags.Bool("gone", false, "wait for the text to leave")
		fresh := flags.Bool("new", false, "require it to come to hold after the last input")
		timeout := flags.Duration("timeout", 30*time.Second, "deadline")
		if err := flags.Parse(q.Args); err != nil {
			return "", err
		}
		if *text == "" {
			return "", errors.New("wait takes --text T")
		}
		predicate := term.HasText(*text)
		if *gone {
			predicate = term.NoText(*text)
		}
		ctx, cancel := context.WithTimeout(context.Background(), *timeout)
		defer cancel()
		var options []term.WaitOption
		if *fresh {
			options = append(options, term.Transition(s.sent))
		}
		_, err := d.WaitFor(ctx, predicate, options...)
		return "", err
	case "shot":
		crop := flags.String("crop", "", "x,y,w,h in cells")
		grid := flags.Bool("grid", false, "draw cell coordinates")
		annotate := flags.Bool("annotate", false, "outline and name the bar, windows and dialogs")
		if err := flags.Parse(q.Args); err != nil {
			return "", err
		}
		frame := d.Screen()
		opts := term.RenderOptions{Grid: *grid}
		if *annotate {
			opts.Outlines = ui.Regions(frame)
		}
		if *crop != "" {
			var x, y, w, h int
			if _, err := fmt.Sscanf(*crop, "%d,%d,%d,%d", &x, &y, &w, &h); err != nil {
				return "", errors.New("--crop takes x,y,w,h")
			}
			// Redact the whole frame, so a secret cut by the crop stays hidden.
			frame = frame.Redacted().Crop(term.Rect{X: x, Y: y, W: w, H: h})
			opts.Origin = term.Point{X: max(x, 0), Y: max(y, 0)}
		}
		files, err := term.Write(s.run.Artifacts+"/shots", fmt.Sprintf("%s-gen%d", time.Now().Format("150405.000"), frame.Generation), frame, opts)
		if err != nil {
			return "", err
		}
		out := bee.HostPath(files.PNG) + "\n" + bee.HostPath(files.ANSI) + "\n" + bee.HostPath(files.Text)
		if files.Missing != "" {
			out += "\nmissing glyphs: " + files.Missing
		}
		return out, nil
	case "diff":
		if len(q.Args) != 2 {
			return "", errors.New("diff takes BEFORE.json AFTER.json")
		}
		var frames [2]term.Snapshot
		for i, path := range q.Args {
			// The paths name the files as they are outside the namespace.
			frame, err := term.Read(bee.RunPath(path))
			if err != nil {
				return "", err
			}
			frames[i] = frame
		}
		list, png, err := term.WriteDiff(s.run.Artifacts+"/shots", "diff-"+time.Now().Format("150405.000"), frames[0], frames[1])
		if err != nil {
			return "", err
		}
		return bee.HostPath(list) + "\n" + bee.HostPath(png), nil
	case "pair":
		if len(q.Args) != 1 {
			return "", errors.New("pair takes a name")
		}
		ctx, cancel := context.WithTimeout(context.Background(), time.Minute)
		defer cancel()
		pairing, err := s.run.Pair(ctx, q.Args[0])
		if err != nil {
			return "", err
		}
		s.pairing, s.client = pairing, nil
		return "waiting for the person in Needs you", nil
	case "tools", "call":
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
		defer cancel()
		if s.client == nil {
			if s.pairing == nil {
				return "", errors.New("pair a client first")
			}
			client, err := s.pairing.Client(ctx)
			if err != nil {
				return "", err
			}
			s.client = client
		}
		if q.Command == "tools" {
			names, err := s.client.Tools(ctx)
			return strings.Join(names, "\n"), err
		}
		if len(q.Args) == 0 {
			return "", errors.New("call takes TOOL [JSON]")
		}
		arguments := map[string]any{}
		if len(q.Args) > 1 {
			if err := json.Unmarshal([]byte(q.Args[1]), &arguments); err != nil {
				return "", fmt.Errorf("arguments: %w", err)
			}
		}
		result, err := s.client.Call(ctx, q.Args[0], arguments)
		return term.Redact(result.Text), err
	case "screen":
		return d.Screen().Redacted().Text(), nil
	case "stop":
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		select {
		case <-d.Done():
		default:
			if err := d.Quit(ctx); err != nil {
				return "", errors.Join(err, s.run.Close(ctx))
			}
		}
		return "stopped", s.run.Close(ctx)
	}
	return "", fmt.Errorf("unknown command %q", q.Command)
}
