// SPDX-License-Identifier: MIT

package ci

import (
	"archive/tar"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"syscall"
)

type inode struct{ device, number uint64 }

// archive writes a tar of files and trees, storing a repeated inode as a hard link.
type archive struct {
	writer *tar.Writer
	seen   map[inode]string
	skip   string
}

func (a *archive) add(source, name string) error {
	if name == a.skip {
		return nil
	}
	info, err := os.Lstat(source)
	if err != nil {
		return err
	}
	link := ""
	if info.Mode()&fs.ModeSymlink != 0 {
		if link, err = os.Readlink(source); err != nil {
			return err
		}
	}
	header, err := tar.FileInfoHeader(info, link)
	if err != nil {
		return err
	}
	header.Name, header.Format = name, tar.FormatPAX
	if status, ok := info.Sys().(*syscall.Stat_t); ok && info.Mode().IsRegular() && status.Nlink > 1 {
		key := inode{uint64(status.Dev), status.Ino}
		if first, repeated := a.seen[key]; repeated && first != name {
			header.Typeflag, header.Linkname, header.Size = tar.TypeLink, first, 0
		} else {
			a.seen[key] = name
		}
	}
	if info.IsDir() {
		header.Name += "/"
	}
	if err := a.writer.WriteHeader(header); err != nil {
		return err
	}
	switch {
	case info.IsDir():
		entries, err := os.ReadDir(source)
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if err := a.add(filepath.Join(source, entry.Name()), name+"/"+entry.Name()); err != nil {
				return err
			}
		}
	case header.Typeflag == tar.TypeReg:
		file, err := os.Open(source)
		if err != nil {
			return err
		}
		defer file.Close()
		_, err = io.Copy(a.writer, file)
		return err
	}
	return nil
}

// writeArchive creates a tar at target; fill adds its members.
func writeArchive(target, skip string, fill func(*archive) error) error {
	file, err := os.Create(target)
	if err != nil {
		return err
	}
	defer file.Close()
	writer := tar.NewWriter(file)
	if err := fill(&archive{writer: writer, seen: map[inode]string{}, skip: skip}); err != nil {
		return err
	}
	if err := writer.Close(); err != nil {
		return err
	}
	return file.Close()
}

// member reads one file of a tar.
func member(source, name string) ([]byte, error) {
	file, err := os.Open(source)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	reader := tar.NewReader(file)
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return nil, fmt.Errorf("%s has no member %s", source, name)
		}
		if err != nil {
			return nil, err
		}
		if header.Name == name {
			return io.ReadAll(reader)
		}
	}
}

func inside(name string) (string, error) {
	clean := path.Clean(strings.TrimLeft(name, "/"))
	if clean == ".." || strings.HasPrefix(clean, "../") {
		return "", errors.New("archive member leaves the destination: " + name)
	}
	return clean, nil
}

// extract unpacks a tar of data files below directory. Members and link targets
// stay inside it, and special files are refused.
func extract(source, directory string) error {
	file, err := os.Open(source)
	if err != nil {
		return err
	}
	defer file.Close()
	root, err := os.OpenRoot(directory)
	if err != nil {
		return err
	}
	defer root.Close()
	reader := tar.NewReader(file)
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if err := unpack(root, header, reader); err != nil {
			return fmt.Errorf("%s: %w", header.Name, err)
		}
	}
}

func unpack(root *os.Root, header *tar.Header, content io.Reader) error {
	name, err := inside(header.Name)
	if err != nil {
		return err
	}
	if header.Typeflag == tar.TypeDir {
		return root.MkdirAll(name, 0o755)
	}
	if err := root.MkdirAll(path.Dir(name), 0o755); err != nil {
		return err
	}
	if info, err := root.Lstat(name); err == nil && !info.IsDir() {
		if err := root.Remove(name); err != nil {
			return err
		}
	}
	switch header.Typeflag {
	case tar.TypeSymlink:
		if path.IsAbs(header.Linkname) {
			return errors.New("absolute link target")
		}
		if _, err := inside(path.Join(path.Dir(name), header.Linkname)); err != nil {
			return err
		}
		return root.Symlink(header.Linkname, name)
	case tar.TypeLink:
		target, err := inside(header.Linkname)
		if err != nil {
			return err
		}
		return root.Link(target, name)
	case tar.TypeReg:
		mode := fs.FileMode(header.Mode) & 0o755
		if mode&0o100 == 0 {
			mode &^= 0o111
		}
		file, err := root.OpenFile(name, os.O_CREATE|os.O_EXCL|os.O_WRONLY, mode|0o600)
		if err != nil {
			return err
		}
		if _, err := io.Copy(file, content); err != nil {
			file.Close()
			return err
		}
		if err := file.Close(); err != nil {
			return err
		}
		return root.Chtimes(name, header.ModTime, header.ModTime)
	}
	return errors.New("special file")
}
