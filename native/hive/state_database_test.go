// SPDX-License-Identifier: MIT

package hive

import (
	"encoding/json"
	"os"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestStateDatabaseIsTheManifestsBinding(t *testing.T) {
	data, err := os.ReadFile("../../wippy.build.json")
	require.NoError(t, err)
	var manifest struct {
		Application struct {
			Data map[string]string `json:"data"`
		} `json:"application"`
	}
	require.NoError(t, json.Unmarshal(data, &manifest))
	require.Equal(t, databaseName, manifest.Application.Data[databaseVariable])
}
