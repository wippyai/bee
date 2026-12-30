package journeys

import (
	"errors"
	"testing"

	"github.com/wippyai/bee/e2e/ui"
)

// The Library's installed list names what is installed from its first paint:
// Bee itself always is, so the list never claims to be empty.
func TestLibraryInstalledList(t *testing.T) {
	j := start(t, "library-installed")
	d := j.display(t, bootSize)
	mark, err := ui.Choose(deadline(t), d.Terminal, "Library")
	if err != nil {
		j.check(t, d, "open Library", d.Screen(), err)
	}
	frame, err := d.WaitFor(deadline(t), ui.WindowShows("Library", "1 installed", "◫ Bee"))
	j.check(t, d, "Library lists Bee", frame, err)
	for _, shown := range d.History() {
		if shown.Generation > mark.Generation && shown.Contains("Nothing installed yet") {
			j.expect(t, "nothing is claimed before the list is read", shown,
				errors.New(`the Library says "Nothing installed yet" while Bee is installed`))
			break
		}
	}
	j.quit(t, d)
}
