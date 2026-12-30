package bee

import (
	"os"
	"path/filepath"
	"testing"
)

func TestLiveConfig(t *testing.T) {
	write := func(content string) string {
		path := filepath.Join(t.TempDir(), "live.toml")
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}
	good := "# comment\nagy = \"/opt/agy\"\naccount = \"one\"\nmodel = \"gemini-helium-high\"\nturn_budget = 12\n"
	config, err := ReadLiveConfig(write(good))
	if err != nil || config != (LiveConfig{Agy: "/opt/agy", Account: "one", Model: LiveModel, TurnBudget: 12}) {
		t.Fatalf("%+v, %v", config, err)
	}
	for _, refused := range []string{
		"agy = \"/opt/agy\"\naccount = \"one\"\nmodel = \"another\"\n",
		"account = \"one\"\nmodel = \"gemini-helium-high\"\n",
		"agy = \"/opt/agy\"\naccount = \"../one\"\nmodel = \"gemini-helium-high\"\n",
		good + "claude = \"/opt/claude\"\n",
	} {
		if _, err := ReadLiveConfig(write(refused)); err == nil {
			t.Errorf("accepted %q", refused)
		}
	}
}

func TestGuardReadsTheModelFromTheCommandLine(t *testing.T) {
	for command, want := range map[string]bool{
		"agy --model gemini-helium-high --conversation x": true,
		"agy --model=gemini-helium-high":                  true,
		"agy --model gemini-hydrogen":                     false,
		"agy --conversation x":                            false,
	} {
		if namesModel(command, LiveModel) != want {
			t.Errorf("%q names the model: %t", command, !want)
		}
	}
}
