// SPDX-License-Identifier: MIT

// Package release checks and publishes release artifacts.
package release

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"

	"github.com/wippyai/bee/tools/internal/cli"
)

// VerifyTarget fails packaging if the Go target or executable architecture of
// the binary differs from GOOS and GOARCH.
func VerifyTarget(args []string) error {
	if len(args) < 1 {
		return errors.New("verify-target needs a binary")
	}
	goos, hasOS := os.LookupEnv("GOOS")
	goarch, hasArch := os.LookupEnv("GOARCH")
	if !hasOS || !hasArch {
		return errors.New("verify-target needs GOOS and GOARCH")
	}
	command := exec.Command("go", "version", "-m", args[0])
	command.Stderr = os.Stderr
	info, err := command.Output()
	if err != nil {
		return err
	}
	file, err := os.Open(args[0])
	if err != nil {
		return err
	}
	defer file.Close()
	header := make([]byte, 32)
	read, err := io.ReadFull(file, header)
	if err != nil && !errors.Is(err, io.ErrUnexpectedEOF) && !errors.Is(err, io.EOF) {
		return err
	}
	if err := checkTarget(string(info), header[:read], goos, goarch); err != nil {
		return err
	}
	fmt.Printf("Validated %s/%s executable with cgo\n", goos, goarch)
	return nil
}

func checkTarget(info string, header []byte, goos, goarch string) error {
	for _, setting := range [][2]string{{"GOOS", goos}, {"GOARCH", goarch}, {"CGO_ENABLED", "1"}} {
		if !strings.Contains(info, setting[0]+"="+setting[1]) {
			return &cli.Exit{Code: 1, Message: setting[0] + " target mismatch"}
		}
	}
	mismatch := errors.New("executable header does not match " + goos + "/" + goarch)
	if goos == "darwin" {
		cpu, known := map[string]uint32{"amd64": 0x01000007, "arm64": 0x0100000C}[goarch]
		if !known || len(header) < 8 || binary.LittleEndian.Uint32(header) != 0xFEEDFACF ||
			binary.LittleEndian.Uint32(header[4:]) != cpu {
			return mismatch
		}
		return nil
	}
	machine, known := map[string]uint16{"amd64": 62, "arm64": 183}[goarch]
	if !known || len(header) < 20 || !bytes.Equal(header[:5], []byte("\x7fELF\x02")) ||
		binary.LittleEndian.Uint16(header[18:20]) != machine {
		return mismatch
	}
	return nil
}
