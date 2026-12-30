package bee

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
)

// LiveModel is the only model a run with a real agent CLI uses.
const LiveModel = "gemini-helium-high"

// LiveConfig is the configuration of the live tier, which lives outside the
// repository.
type LiveConfig struct {
	// Agy is the agy executable, Account the name of the signed-in account
	// under ~/.agy-profiles, and Model the model its windows run.
	Agy, Account, Model string
	// TurnBudget is the most agent turns a journey starts.
	TurnBudget int
}

// ReadLiveConfig reads a file of `key = "value"` lines.
func ReadLiveConfig(path string) (LiveConfig, error) {
	config := LiveConfig{TurnBudget: 20}
	if path == "" {
		return config, errors.New("set BEE_E2E_LIVE to the configuration of the live tier")
	}
	file, err := os.Open(path)
	if err != nil {
		return config, err
	}
	defer file.Close()
	lines := bufio.NewScanner(file)
	for lines.Scan() {
		line := strings.TrimSpace(lines.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		name, value, ok := strings.Cut(line, "=")
		if !ok {
			return config, fmt.Errorf("%s: a line is not key = value", path)
		}
		name, value = strings.TrimSpace(name), strings.TrimSpace(value)
		if unquoted, err := strconv.Unquote(value); err == nil {
			value = unquoted
		}
		switch name {
		case "agy":
			config.Agy = value
		case "account":
			config.Account = value
		case "model":
			config.Model = value
		case "turn_budget":
			if config.TurnBudget, err = strconv.Atoi(value); err != nil {
				return config, fmt.Errorf("%s: turn_budget: %w", path, err)
			}
		default:
			return config, fmt.Errorf("%s: unknown key %s", path, name)
		}
	}
	if err := lines.Err(); err != nil {
		return config, err
	}
	switch {
	case config.Model != LiveModel:
		return config, fmt.Errorf("the live tier runs only the model %s", LiveModel)
	case config.Agy == "" || config.Account == "" || strings.ContainsAny(config.Account, "/.") || config.TurnBudget < 1:
		return config, fmt.Errorf("%s names no agy, account or turn budget", path)
	}
	return config, nil
}
