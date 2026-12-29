package term

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"flag"
	"fmt"
	"image"
	"image/png"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
	"unicode"

	"github.com/wippyai/tty/vt/screen"
	"golang.org/x/sys/unix"
)

var update = flag.Bool("update", false, "rewrite the golden image")

const helperEnv = "TERM_TEST_HELPER"

func TestMain(m *testing.M) {
	if mode := os.Getenv(helperEnv); mode != "" {
		os.Exit(helper(mode))
	}
	os.Exit(m.Run())
}

// helper is the child of the tests that need a real PTY.
func helper(mode string) int {
	switch mode {
	case "queries":
		state, err := unix.IoctlGetTermios(0, unix.TCGETS)
		if err != nil {
			return 1
		}
		state.Lflag &^= unix.ICANON | unix.ECHO
		if err := unix.IoctlSetTermios(0, unix.TCSETS, state); err != nil {
			return 1
		}
		fmt.Print("\x1b[c")
		fmt.Print("\x1b[3;5H\x1b[6n")
		var answer []byte
		one := make([]byte, 1)
		for !bytes.HasSuffix(answer, []byte("R")) {
			if _, err := os.Stdin.Read(one); err != nil {
				return 1
			}
			answer = append(answer, one[0])
		}
		fmt.Printf("\x1b[1;1Hanswered %q", answer)
	case "echo":
		fmt.Println("label ready")
		lines := bufio.NewScanner(os.Stdin)
		for lines.Scan() {
			switch line := lines.Text(); line {
			case "redraw":
				fmt.Print("\x1b[2J\x1b[Hlabel ready\r\n")
			case "clear":
				fmt.Print("\x1b[2J\x1b[H")
			case "quit":
				return 3
			default:
				fmt.Println("got " + line)
			}
		}
	}
	return 0
}

func start(t *testing.T, mode string) *Terminal {
	t.Helper()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	term, err := Start(Options{Path: self, Env: []string{helperEnv + "=" + mode}, Size: Size{Cols: 60, Rows: 10}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = term.Close(ctx)
	})
	return term
}

func within(t *testing.T, d time.Duration) context.Context {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), d)
	t.Cleanup(cancel)
	return ctx
}

func TestCells(t *testing.T) {
	s := Replay(Size{Cols: 20, Rows: 3}, []byte("a\u4e16b e\u0301|\x1b[31;44mX\x1b[38;5;200mY\x1b[38;2;1;2;3;1;4mZ\x1b[0mn"))
	row := s.Cells[0]
	if row[1].G != "\u4e16" || row[1].W != 2 || row[2].W != 0 || row[3].G != "b" {
		t.Errorf("wide glyph cells: %+v %+v %+v", row[1], row[2], row[3])
	}
	if row[5].G != "e\u0301" || row[5].W != 1 {
		t.Errorf("combining mark cell: %+v", row[5])
	}
	if row[7].Fg != "i1" || row[7].Bg != "i4" || row[8].Fg != "i200" || row[9].Fg != "#010203" {
		t.Errorf("colors: %+v %+v %+v", row[7], row[8], row[9])
	}
	if style := row[9].Style(); style.Attrs == 0 || style.Underline == 0 {
		t.Errorf("attributes: %+v", style)
	}
	if row[10].Fg != "" || row[10].Bg != "" || row[10].Attrs != 0 {
		t.Errorf("default cell: %+v", row[10])
	}
	if got := s.Row(0); got != "a\u4e16b e\u0301|XYZn" {
		t.Errorf("row text %q", got)
	}
	if at := s.Find("b"); len(at) != 1 || at[0] != (Point{X: 3, Y: 0}) {
		t.Errorf("find after a wide glyph: %v", at)
	}
}

func TestAlternateScreenAndCursor(t *testing.T) {
	s := Replay(Size{Cols: 10, Rows: 3}, []byte("primary\x1b[?1049h\x1b[Halt\x1b[?25l\x1b[4 q"))
	if !s.Alternate || s.Row(0) != "alt" || s.Cursor.Visible || s.Cursor.Shape != screen.CursorUnderline {
		t.Errorf("alternate: %v %q %+v", s.Alternate, s.Row(0), s.Cursor)
	}
	s = Replay(Size{Cols: 10, Rows: 3}, []byte("primary\x1b[?1049h\x1b[Halt\x1b[?1049l"))
	if s.Alternate || s.Row(0) != "primary" {
		t.Errorf("primary: %v %q", s.Alternate, s.Row(0))
	}
}

func TestSynchronizedOutput(t *testing.T) {
	term := newTerminal(Size{Cols: 20, Rows: 2})
	term.feed([]byte("before"))
	term.feed([]byte("\x1b[?2026h\x1b[Hduring"))
	if got := term.Screen().Row(0); got != "before" {
		t.Fatalf("an open update is observable: %q", got)
	}
	term.feed([]byte("\x1b[?20"))
	term.feed([]byte("26l"))
	if got := term.Screen().Row(0); got != "during" {
		t.Fatalf("a completed update: %q", got)
	}
	// Both frames of one read are committed, the first before the second.
	from := term.Screen().Generation
	term.feed([]byte("\x1b[?2026h\x1b[Hfirst \x1b[?2026l\x1b[?2026h\x1b[Hsecond\x1b[?2026l\x1b[?2026h\x1b[Hthird"))
	var rows []string
	for _, frame := range term.History() {
		if frame.Generation > from {
			rows = append(rows, frame.Row(0))
		}
	}
	if strings.Join(rows, ",") != "first,second" {
		t.Errorf("committed frames %q", rows)
	}
}

func TestSynchronizedOutputThatNeverEnds(t *testing.T) {
	term := newTerminal(Size{Cols: 20, Rows: 2})
	term.feed([]byte("\x1b[?2026hstuck"))
	frame, err := term.WaitFor(within(t, 5*time.Second), HasText("stuck"))
	if err != nil {
		t.Fatal(err)
	}
	if !frame.Torn {
		t.Error("the frame is not marked torn")
	}
}

// sent drains what the terminal queued for its child.
func sent(term *Terminal) string {
	term.out.mu.Lock()
	defer term.out.mu.Unlock()
	joined := bytes.Join(term.out.chunks, nil)
	term.out.chunks = nil
	return string(joined)
}

func TestKeyEncoding(t *testing.T) {
	cases := []struct {
		name, modes, key, want string
	}{
		{"enter", "", "enter", "\r"},
		{"escape", "", "esc", "\x1b"},
		{"ctrl+q", "", "ctrl+q", "\x11"},
		{"alt+tab", "", "alt+tab", "\x1b\t"},
		{"shift+tab", "", "shift+tab", "\x1b[Z"},
		{"arrow", "", "up", "\x1b[A"},
		{"arrow in application mode", "\x1b[?1h", "up", "\x1bOA"},
		{"modified arrow", "", "ctrl+up", "\x1b[1;5A"},
		{"f1", "", "f1", "\x1bOP"},
		{"f10", "", "shift+f10", "\x1b[21;2~"},
		{"upper case", "", "A", "A"},
		{"kitty escape", "\x1b[>1u", "esc", "\x1b[27u"},
		{"kitty ctrl+q", "\x1b[>1u", "ctrl+q", "\x1b[113;5u"},
		{"kitty plain letter", "\x1b[>1u", "q", "q"},
		{"kitty popped", "\x1b[>1u\x1b[<u", "esc", "\x1b"},
		{"kitty release reported", "\x1b[>3u", "esc", "\x1b[27u\x1b[27;1:3u"},
	}
	for _, c := range cases {
		term := newTerminal(Size{Cols: 20, Rows: 2})
		term.feed([]byte(c.modes))
		if _, err := term.Key(c.key); err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		if got := sent(term); got != c.want {
			t.Errorf("%s: sent %q, want %q", c.name, got, c.want)
		}
	}
	if _, err := ParseKey("hyperdrive"); err == nil {
		t.Error("an unknown key is accepted")
	}
}

func TestTextPasteAndMouseEncoding(t *testing.T) {
	term := newTerminal(Size{Cols: 20, Rows: 5})
	if _, err := term.Type("Ab c\n"); err != nil {
		t.Fatal(err)
	}
	if got := sent(term); got != "Ab c\r" {
		t.Errorf("typed %q", got)
	}
	_, _ = term.Paste("one\ntwo")
	if got := sent(term); got != "one\rtwo" {
		t.Errorf("unbracketed paste %q", got)
	}
	if _, err := term.Click(Point{1, 1}, Left); !errors.Is(err, ErrNoMouse) {
		t.Errorf("click without mouse tracking: %v", err)
	}
	term.feed([]byte("\x1b[?2004h\x1b[?1002h\x1b[?1006h"))
	_, _ = term.Paste("one\ntwo")
	if got := sent(term); got != "\x1b[200~one\ntwo\x1b[201~" {
		t.Errorf("bracketed paste %q", got)
	}
	_, _ = term.Click(Point{4, 2}, Right)
	if got := sent(term); got != "\x1b[<2;5;3M\x1b[<2;5;3m" {
		t.Errorf("click %q", got)
	}
	_, _ = term.Drag(Point{0, 0}, Point{2, 0})
	if got := sent(term); got != "\x1b[<0;1;1M\x1b[<32;2;1M\x1b[<32;3;1M\x1b[<0;3;1m" {
		t.Errorf("drag %q", got)
	}
	_, _ = term.Wheel(Point{0, 0}, -2)
	if got := sent(term); got != "\x1b[<64;1;1M\x1b[<64;1;1M" {
		t.Errorf("wheel %q", got)
	}
}

func TestRepliesReachTheChild(t *testing.T) {
	term := start(t, "queries")
	frame, err := term.WaitFor(within(t, 20*time.Second), HasText("answered"))
	if err != nil {
		t.Fatal(err)
	}
	if want := `answered "\x1b[?62;22c\x1b[3;5R"`; frame.Row(0) != want {
		t.Errorf("the child read %q", frame.Row(0))
	}
}

func TestTransitionRefusesWhatIsAlreadyShown(t *testing.T) {
	term := start(t, "echo")
	ctx := within(t, 20*time.Second)
	if _, err := term.WaitFor(ctx, HasText("label ready")); err != nil {
		t.Fatal(err)
	}
	mark, err := term.Type("other\n")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := term.WaitFor(ctx, HasText("got other")); err != nil {
		t.Fatal(err)
	}
	var failed *WaitError
	_, err = term.WaitFor(within(t, 300*time.Millisecond), HasText("label ready"), Transition(mark))
	if !errors.As(err, &failed) || !errors.Is(err, context.DeadlineExceeded) || len(failed.Frames) == 0 || failed.Observed != "1 occurrences" {
		t.Fatalf("a label already on screen passes: %v", err)
	}
	// The same label passes once it has left the screen and returned, though
	// the wait starts after both happened.
	mark, err = term.Type("clear\n")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := term.WaitFor(ctx, NoText("label ready"), After(mark)); err != nil {
		t.Fatal(err)
	}
	redraw, err := term.Type("redraw\n")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := term.WaitFor(ctx, HasText("label ready"), After(redraw)); err != nil {
		t.Fatal(err)
	}
	if _, err := term.WaitFor(ctx, HasText("label ready"), Transition(mark)); err != nil {
		t.Fatal(err)
	}
}

func TestAfterRequiresANewerFrame(t *testing.T) {
	term := newTerminal(Size{Cols: 20, Rows: 2})
	term.feed([]byte("shown"))
	mark := term.Mark()
	if _, err := term.WaitFor(within(t, 100*time.Millisecond), HasText("shown"), After(mark)); err == nil {
		t.Fatal("the frame at the mark passes")
	}
	term.feed([]byte(" more"))
	if _, err := term.WaitFor(within(t, time.Second), HasText("shown"), After(mark)); err != nil {
		t.Fatal(err)
	}
}

func TestExitEndsWaitsAndResizeReachesTheChild(t *testing.T) {
	term := start(t, "echo")
	ctx := within(t, 20*time.Second)
	if _, err := term.WaitFor(ctx, HasText("label ready")); err != nil {
		t.Fatal(err)
	}
	if _, err := term.Resize(Size{Cols: 80, Rows: 12}); err != nil {
		t.Fatal(err)
	}
	if s := term.Screen(); s.Cols != 80 || s.Rows != 12 {
		t.Fatalf("resized to %dx%d", s.Cols, s.Rows)
	}
	mark, err := term.Type("quit\n")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := term.WaitFor(ctx, HasText("never"), Transition(mark)); !errors.Is(err, ErrExited) {
		t.Fatalf("wait across an exit: %v", err)
	}
	if code, err := term.Wait(ctx); err != nil || code != 3 {
		t.Fatalf("exit %d %v", code, err)
	}
}

var sgr = regexp.MustCompile("\x1b\\[[0-9;:]*m")

func TestANSIHoldsOnlyStyleTextAndNewlines(t *testing.T) {
	s := Replay(Size{Cols: 30, Rows: 3}, []byte("\x1b]0;title\x07\x1b[2;1H\x1b[32mgreen\x1b]52;c;aGk=\x07\x1bP1$r\x1b\\ \x1b[5;5r tail"))
	s.Cells[0][0] = Cell{G: "\x1b]0;x\x07\r\u009b", W: 1}
	out := s.ANSI()
	for _, r := range sgr.ReplaceAllString(out, "") {
		if r != '\n' && unicode.IsControl(r) {
			t.Fatalf("control %U in %q", r, out)
		}
	}
	again := Replay(Size{Cols: 30, Rows: 4}, []byte(strings.ReplaceAll(out, "\n", "\r\n")))
	if again.Row(1) != s.Row(1) || again.Cells[1][0].Fg != "i2" {
		t.Errorf("replaying the export shows %q", again.Row(1))
	}
}

func fixture() Snapshot {
	s := Replay(Size{Cols: 36, Rows: 6}, []byte(
		"\x1b[1;38;2;245;185;66m BEE ▾ \x1b[0m Desktop ✓ \u4e16\r\n"+
			"╭─ Box ──────────── − □ × ╮\r\n"+
			"│\x1b[7m ▀▄█▌▐░▒▓▖▗▘ \x1b[0m ⠋⣿ ╱╲╳ ┄┆║╬ │\r\n"+
			"├───┬───┤ \x1b[4munder\x1b[0m \x1b[9mstrike\x1b[0m\r\n"+
			"╰───┴───╯ \x1b[2mfaint\x1b[0m \x1b[48;5;25;97mbg\x1b[0m\r\n"+
			"> "))
	return s
}

func TestPNGGolden(t *testing.T) {
	got, missing := Render(fixture(), RenderOptions{})
	if len(missing) != 1 || missing[0] != '\u4e16' {
		t.Errorf("glyphs without a font: %q", string(missing))
	}
	golden := filepath.Join("testdata", "frame.png")
	if *update {
		if err := WritePNG(golden, got); err != nil {
			t.Fatal(err)
		}
	}
	f, err := os.Open(golden)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	want, err := png.Decode(f)
	if err != nil {
		t.Fatal(err)
	}
	if want.Bounds() != got.Bounds() {
		t.Fatalf("size %v, golden %v", got.Bounds(), want.Bounds())
	}
	for y := range want.Bounds().Dy() {
		for x := range want.Bounds().Dx() {
			r1, g1, b1, _ := want.At(x, y).RGBA()
			r2, g2, b2, _ := got.At(x, y).RGBA()
			if r1 != r2 || g1 != g2 || b1 != b2 {
				t.Fatalf("pixel (%d,%d) differs", x, y)
			}
		}
	}
}

func TestBoxDrawingJoins(t *testing.T) {
	img, _ := Render(Replay(Size{Cols: 3, Rows: 3}, []byte("╭─╮\r\n│ │\r\n╰─╯")), RenderOptions{})
	rgba := img.(*image.RGBA)
	lit := func(x, y int) bool { return rgba.RGBAAt(x, y) == defaultFg }
	for x := cellW; x < 2*cellW; x++ {
		if !lit(x, cellH/2) {
			t.Fatalf("gap in the top border at x=%d", x)
		}
	}
	for y := cellH; y < 2*cellH; y++ {
		if !lit(cellW/2, y) {
			t.Fatalf("gap in the left border at y=%d", y)
		}
	}
	for _, x := range []int{cellW - 1, cellW, 2*cellW - 1, 2 * cellW} {
		if !lit(x, cellH/2) {
			t.Fatalf("corner does not meet the border at x=%d", x)
		}
	}
}

func TestRedactionPreservesWidths(t *testing.T) {
	secret := "sk-abcdefghijklmnopqrstuv"
	s := Replay(Size{Cols: 80, Rows: 3}, []byte("key "+secret+" end\r\nAuthorization: Bearer abcdef0123456789 |\r\n\u4e16 a.person@example.com |"))
	r := s.Redacted()
	for _, hidden := range []string{secret, "abcdef0123456789", "a.person@example.com"} {
		if strings.Contains(r.Text(), hidden) || strings.Contains(r.ANSI(), hidden) {
			t.Errorf("%q survives:\n%s", hidden, r.Text())
		}
	}
	for y := range s.Cells {
		width := func(row []Cell) (n int) {
			for _, c := range row {
				n += int(c.W)
			}
			return n
		}
		if width(r.Cells[y]) != width(s.Cells[y]) || len(r.Cells[y]) != len(s.Cells[y]) {
			t.Errorf("row %d changes width", y)
		}
	}
	if got := r.Find("end"); len(got) != 1 || got[0] != s.Find("end")[0] {
		t.Errorf("text after a secret moves: %v", got)
	}
	if s.Row(0) == r.Row(0) || !strings.Contains(s.Row(0), secret) {
		t.Error("redaction changes its source")
	}
	if got := Redact("token=0123456789abcdef ok"); got != "token=**************** ok" {
		t.Errorf("redacted %q", got)
	}
}

func TestWriteAndCrop(t *testing.T) {
	dir := t.TempDir()
	frame := fixture()
	files, err := Write(dir, "frame", frame, RenderOptions{Grid: true})
	if err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{files.JSON, files.ANSI, files.Text, files.PNG} {
		if info, err := os.Stat(path); err != nil || info.Size() == 0 {
			t.Errorf("%s: %v", path, err)
		}
	}
	back, err := Read(files.JSON)
	if err != nil || back.Text() != frame.Text() || back.Cells[0][1].Fg != frame.Cells[0][1].Fg {
		t.Errorf("the JSON form differs: %v", err)
	}
	crop := frame.Crop(Rect{X: 1, Y: 0, W: 5, H: 2})
	if crop.Cols != 5 || crop.Rows != 2 || crop.Row(0) != "BEE ▾" || crop.Cursor.Visible {
		t.Errorf("crop %dx%d %q %+v", crop.Cols, crop.Rows, crop.Row(0), crop.Cursor)
	}
	sheets := ContactSheets([]Tile{{Label: "one", Frame: frame}, {Label: "two", Frame: crop}})
	if len(sheets) != 1 || sheets[0].Bounds().Empty() {
		t.Error("empty contact sheet")
	}
}

func TestRedactionFollowsAWrappedSecret(t *testing.T) {
	secret := "sk-abcdefghijklmnopqrstuvwxyz0123456789"
	for name, output := range map[string]string{
		"terminal rows": "key sk-abcdefghijklmnop\r\nqrstuvwxyz0123456789 end",
		"window body":   "│ key sk-abcdefghijklmnop │ other\r\n│ qrstuvwxyz0123456789    │ pane\r\n",
	} {
		cols := 23
		if name == "window body" {
			cols = 34
		}
		shown := Replay(Size{Cols: cols, Rows: 4}, []byte(output)).Redacted().Text()
		for _, part := range []string{"sk-abc", "lmnop", "qrstuv", secret[len(secret)-6:]} {
			if strings.Contains(shown, part) {
				t.Errorf("%s keeps %q:\n%s", name, part, shown)
			}
		}
		if !strings.Contains(shown, "key ") {
			t.Errorf("%s loses its text:\n%s", name, shown)
		}
	}
}

func TestRedactionKeepsUnwrappedRowsApart(t *testing.T) {
	shown := Replay(Size{Cols: 40, Rows: 3}, []byte("the token\r\nnext row")).Redacted().Text()
	if !strings.Contains(shown, "next row") {
		t.Errorf("a short row is chained to the next:\n%s", shown)
	}
}

func TestDiffListsChangedCells(t *testing.T) {
	before := Replay(Size{Cols: 10, Rows: 3}, []byte("abc\r\nxyz"))
	after := Replay(Size{Cols: 10, Rows: 3}, []byte("aBC\r\nxyZ"))
	changes := Diff(before, after)
	var at []Point
	for _, c := range changes {
		at = append(at, c.At)
	}
	if want := []Point{{1, 0}, {2, 0}, {2, 1}}; !slices.Equal(at, want) {
		t.Fatalf("changes at %v, want %v", at, want)
	}
	if want := []Rect{{X: 1, Y: 0, W: 2, H: 1}, {X: 2, Y: 1, W: 1, H: 1}}; !slices.Equal(ChangedRects(changes), want) {
		t.Errorf("rects %v, want %v", ChangedRects(changes), want)
	}
	if len(Diff(before, before)) != 0 {
		t.Error("a frame differs from itself")
	}
}

func TestContactSheetsKeepEachPageWithinTheBound(t *testing.T) {
	frame := Replay(Size{Cols: 150, Rows: 42}, []byte("hello"))
	tiles := make([]Tile, 9)
	for i := range tiles {
		tiles[i] = Tile{Label: "frame", Frame: frame}
	}
	pages := ContactSheets(tiles)
	if len(pages) < 2 {
		t.Fatalf("nine frames of 150x42 make %d page", len(pages))
	}
	for _, page := range pages {
		if size := page.Bounds().Size(); size.X > sheetBound || size.Y > sheetBound {
			t.Errorf("a page is %v", size)
		}
	}
}
