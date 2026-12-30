package release

import (
	"encoding/binary"
	"testing"
)

func elf(machine uint16) []byte {
	header := make([]byte, 32)
	copy(header, "\x7fELF\x02")
	binary.LittleEndian.PutUint16(header[18:], machine)
	return header
}

func macho(cpu uint32) []byte {
	header := make([]byte, 32)
	binary.LittleEndian.PutUint32(header, 0xFEEDFACF)
	binary.LittleEndian.PutUint32(header[4:], cpu)
	return header
}

func TestCheckTarget(t *testing.T) {
	info := func(goos, goarch, cgo string) string {
		return "build\tCGO_ENABLED=" + cgo + "\nbuild\tGOARCH=" + goarch + "\nbuild\tGOOS=" + goos + "\n"
	}
	for _, c := range []struct {
		goos, goarch string
		header       []byte
	}{{"linux", "amd64", elf(62)}, {"linux", "arm64", elf(183)},
		{"darwin", "amd64", macho(0x01000007)}, {"darwin", "arm64", macho(0x0100000C)}} {
		if err := checkTarget(info(c.goos, c.goarch, "1"), c.header, c.goos, c.goarch); err != nil {
			t.Errorf("%s/%s: %v", c.goos, c.goarch, err)
		}
	}
	for name, err := range map[string]error{
		"GOOS target mismatch":        checkTarget(info("darwin", "amd64", "1"), elf(62), "linux", "amd64"),
		"GOARCH target mismatch":      checkTarget(info("linux", "arm64", "1"), elf(62), "linux", "amd64"),
		"CGO_ENABLED target mismatch": checkTarget(info("linux", "amd64", "0"), elf(62), "linux", "amd64"),
	} {
		if err == nil || err.Error() != name {
			t.Errorf("want %q, got %v", name, err)
		}
	}
	if checkTarget(info("linux", "amd64", "1"), elf(183), "linux", "amd64") == nil ||
		checkTarget(info("darwin", "arm64", "1"), elf(183), "darwin", "arm64") == nil ||
		checkTarget(info("linux", "amd64", "1"), nil, "linux", "amd64") == nil {
		t.Error("a foreign header passes")
	}
}
