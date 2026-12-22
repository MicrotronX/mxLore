package main

import "os"

// restrictFileACL limits path to its owner (mode 0600).
func restrictFileACL(path string) error {
	return os.Chmod(path, 0o600)
}

// createPrivateFile creates a new file (failing if it exists) with mode 0600
// from the start; the umask can only remove bits from it.
func createPrivateFile(path string) (*os.File, error) {
	return os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
}

// writePrivateFile writes b atomically to path: a 0600 temp file is renamed over path.
func writePrivateFile(path string, b []byte) error {
	tmp := path + ".tmp"
	if err := os.Remove(tmp); err != nil && !os.IsNotExist(err) {
		return err
	}
	f, err := createPrivateFile(tmp)
	if err != nil {
		return err
	}
	if _, err := f.Write(b); err != nil {
		f.Close()
		os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		os.Remove(tmp)
		return err
	}
	return nil
}
