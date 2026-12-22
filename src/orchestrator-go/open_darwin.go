package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

var errCodeNotFound = errors.New("code not found")

const (
	openBin      = "/usr/bin/open"
	vscodeBundle = "com.microsoft.VSCode"
)

// openExplorer shows dir in Finder (open(1) opens a folder in Finder).
func openExplorer(dir string) error {
	dir, err := absDir(dir)
	if err != nil {
		return err
	}
	cmd := exec.Command(openBin, dir)
	if err := cmd.Start(); err != nil {
		return err
	}
	go cmd.Wait()
	return nil
}

// openVSCode starts VS Code through the `code` launcher found on the PATH of
// the login shell (a .app start has only launchd's minimal PATH). Without it
// the app is opened by bundle identifier (open -b); if that fails too, VS Code
// is taken as not installed.
func openVSCode(dir string) error {
	dir, err := absDir(dir)
	if err != nil {
		return err
	}
	if bin := findInPath("code", loginPath()); bin != "" {
		cmd := exec.Command(bin, dir)
		if err := cmd.Start(); err != nil {
			return err
		}
		go cmd.Wait()
		return nil
	}
	if p, err := exec.LookPath("code"); err == nil {
		cmd := exec.Command(p, dir)
		if err := cmd.Start(); err != nil {
			return err
		}
		go cmd.Wait()
		return nil
	}
	if err := exec.Command(openBin, "-b", vscodeBundle, dir).Run(); err != nil {
		return errCodeNotFound
	}
	return nil
}

// absDir returns dir as a clean absolute path, so it can never read as an option.
func absDir(dir string) (string, error) {
	dir = filepath.Clean(dir)
	if !filepath.IsAbs(dir) {
		return "", errors.New("path not absolute")
	}
	return dir, nil
}

// findInPath looks for an executable file name in the ':'-separated list.
func findInPath(name, list string) string {
	for _, d := range strings.Split(list, ":") {
		if d == "" {
			continue
		}
		p := filepath.Join(d, name)
		if st, err := os.Stat(p); err == nil && st.Mode().IsRegular() && st.Mode()&0o111 != 0 {
			return p
		}
	}
	return ""
}
