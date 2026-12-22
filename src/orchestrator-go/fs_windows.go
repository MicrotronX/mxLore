package main

import (
	"os"
	"strings"
)

// fsRoots lists the drives A:..Z: that exist; the folder browser starts there.
func fsRoots() []dirEntry {
	var out []dirEntry
	for c := 'A'; c <= 'Z'; c++ {
		d := string(c) + `:\`
		if st, err := os.Stat(d); err == nil && st.IsDir() {
			out = append(out, dirEntry{Name: string(c) + ":", Path: d})
		}
	}
	return out
}

// hideDirName reports whether the folder browser skips a folder of this name.
func hideDirName(name string) bool {
	return strings.HasPrefix(name, "$") || strings.HasPrefix(name, ".")
}

// isDirEntry reports whether a directory entry is a folder to list.
func isDirEntry(_ string, e os.DirEntry) bool { return e.IsDir() }

// samePath reports whether two project paths denote the same folder.
// NTFS paths are compared case-insensitively.
func samePath(a, b string) bool { return strings.EqualFold(a, b) }
