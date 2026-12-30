// SPDX-License-Identifier: MIT

package pin

import (
	"errors"
	"fmt"
	"os"
	"regexp"

	"github.com/wippyai/bee/tools/internal/cli"
	"github.com/wippyai/bee/tools/internal/pyjson"
	"github.com/wippyai/bee/tools/internal/pytext"
	"github.com/wippyai/bee/tools/internal/semver"
)

const applicationFile = "wippy.yaml"

var versionLine = regexp.MustCompile(`(?m)^version: .*$`)

// ReleaseVersion gives the bee/bee module the version it is released as, in
// wippy.yaml, which the packer takes the module's identity from, and in the
// bee/bee pack entry of wippy.build.json.
func ReleaseVersion(args []string) error {
	if len(args) != 1 || !semver.Valid(args[0]) {
		return cli.Usage("usage: release-version <semantic version>")
	}
	version := args[0]
	text, err := pytext.ReadText(applicationFile)
	if err != nil {
		return err
	}
	line := versionLine.FindStringIndex(text)
	if line == nil {
		return errors.New("wippy.yaml declares no version")
	}
	manifest, _, err := readManifest(manifestFile)
	if err != nil {
		return err
	}
	application, err := object(manifest, "application")
	if err != nil {
		return err
	}
	packs, err := objects(application, "packs")
	if err != nil {
		return err
	}
	var bee []*pyjson.Object
	for _, pack := range packs {
		if module, _ := pack.Get("module"); module == "bee/bee" {
			bee = append(bee, pack)
		}
	}
	if len(bee) != 1 {
		return errors.New("wippy.build.json has no single bee/bee pack")
	}
	bee[0].Set("version", version)
	// Both files are valid before either changes.
	if err := os.WriteFile(applicationFile, []byte(text[:line[0]]+"version: "+version+text[line[1]:]), 0o644); err != nil {
		return err
	}
	if err := rewrite(manifestFile, manifest, "\n"); err != nil {
		return err
	}
	fmt.Println(version)
	return nil
}
