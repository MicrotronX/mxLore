//go:build !windows

package main

import (
	"os"
	"path/filepath"
	"strings"
)

// fsRoots lists the roots of the folder browser: "/" and the user's home
// folder (os.UserHomeDir returns $HOME on Unix, including macOS).
func fsRoots() []dirEntry {
	out := []dirEntry{{Name: "/", Path: "/"}}
	if home, err := os.UserHomeDir(); err == nil && filepath.IsAbs(home) {
		home = filepath.Clean(home)
		if home != "/" {
			if st, err := os.Stat(home); err == nil && st.IsDir() {
				out = append(out, dirEntry{Name: "~", Path: home})
			}
		}
	}
	return out
}

// hideDirName reports whether the folder browser skips a folder of this name.
func hideDirName(name string) bool { return strings.HasPrefix(name, ".") }

// isDirEntry reports whether a directory entry is a folder to list. The type
// of an os.DirEntry comes from the directory read without following links, so
// a symbolic link to a folder is resolved with os.Stat.
func isDirEntry(dir string, e os.DirEntry) bool {
	if e.IsDir() {
		return true
	}
	if e.Type()&os.ModeSymlink != 0 {
		st, err := os.Stat(filepath.Join(dir, e.Name()))
		return err == nil && st.IsDir()
	}
	return false
}

// samePath reports whether two project paths denote the same folder. Whether a
// volume ignores case is a property of the volume (APFS can be formatted
// either way), so the paths are not compared case-insensitively. Instead,
// when both exist they are compared by identity with os.SameFile (device and
// inode on Unix), which is true for differently spelled paths on a
// case-insensitive volume and false on a case-sensitive one. If either path
// does not exist, the cleaned strings are compared.
func samePath(a, b string) bool {
	a, b = filepath.Clean(a), filepath.Clean(b)
	if a == b {
		return true
	}
	sa, err := os.Stat(a)
	if err != nil {
		return false
	}
	sb, err := os.Stat(b)
	if err != nil {
		return false
	}
	return os.SameFile(sa, sb)
}
