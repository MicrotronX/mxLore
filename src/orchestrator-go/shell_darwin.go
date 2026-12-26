package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"
)

// defaultShell is macOS's default login shell (zsh since macOS Catalina).
const defaultShell = "/bin/zsh"

// userShell returns the login shell of the user: $SHELL when it names an
// executable file by absolute path, else defaultShell.
func userShell() string {
	if sh := os.Getenv("SHELL"); filepath.IsAbs(sh) {
		if st, err := os.Stat(sh); err == nil && st.Mode().IsRegular() && st.Mode()&0o111 != 0 {
			return sh
		}
	}
	return defaultShell
}

// isCshFamily reports whether sh is csh or tcsh, which take the combined flag
// -ic instead of separate -i -l -c.
func isCshFamily(sh string) bool {
	b := filepath.Base(sh)
	return b == "csh" || b == "tcsh"
}

// shQuote quotes s as one POSIX shell word.
func shQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// shellQuote quotes s as one argument for the shell that starts Claude.
func shellQuote(s string) string { return shQuote(s) }

// shellArgs builds argv (without argv[0]) for the login shell: an interactive
// login shell for a plain terminal, or one running spec as its command. With
// keepShell the shell is replaced by a fresh login shell once the command ends
// (the counterpart of PowerShell -NoExit).
func shellArgs(sh string, spec launchSpec) []string {
	if !spec.run {
		return []string{"-l"}
	}
	cmd := spec.claudeCmd + spec.claudeArg
	if spec.keepShell {
		cmd += "; exec " + shQuote(sh) + " -l"
	}
	if isCshFamily(sh) {
		return []string{"-ic", cmd}
	}
	return []string{"-i", "-l", "-c", cmd}
}

var (
	loginPathOnce sync.Once
	loginPathVal  string
)

// loginPath returns PATH as the user's login shell sets it ("" if it could not
// be read). An app started from Finder or the Dock gets only the minimal PATH
// of launchd, so tools installed through the shell profile would be missed.
// The shell is run as `-i -l -c` with stdin closed and the value wrapped in
// markers so profile output is ignored; the same approach VS Code uses to
// resolve the shell environment (src/vs/platform/shell/node/shellEnv.ts).
func loginPath() string {
	loginPathOnce.Do(func() { loginPathVal = readLoginPath() })
	return loginPathVal
}

func readLoginPath() string {
	var rb [8]byte
	if _, err := rand.Read(rb[:]); err != nil {
		return ""
	}
	mark := hex.EncodeToString(rb[:])
	sh := userShell()
	script := `printf '%s' "` + mark + `${PATH}` + mark + `"`
	args := []string{"-i", "-l", "-c", script}
	if isCshFamily(sh) {
		args = []string{"-ic", script}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, sh, args...)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
	cmd.WaitDelay = time.Second
	var out bytes.Buffer
	cmd.Stdout = &out // Stdin and Stderr stay nil (/dev/null)
	if err := cmd.Run(); err != nil {
		return ""
	}
	s := out.String()
	i := strings.Index(s, mark)
	if i < 0 {
		return ""
	}
	s = s[i+len(mark):]
	j := strings.Index(s, mark)
	if j < 0 {
		return ""
	}
	return s[:j]
}

// setEnv sets name=value in env, replacing an existing entry.
func setEnv(env []string, name, value string) []string {
	kv := name + "=" + value
	for i, e := range env {
		if strings.HasPrefix(e, name+"=") {
			env[i] = kv
			return env
		}
	}
	return append(env, kv)
}

// platformEnv prepares the tab environment: PATH from the login shell (entries
// of the current PATH that it lacks are kept at the end), and the terminal type
// of the xterm.js front end.
func platformEnv(env []string) []string {
	if lp := loginPath(); lp != "" {
		merged := strings.Split(lp, ":")
		seen := make(map[string]bool, len(merged))
		for _, d := range merged {
			seen[d] = true
		}
		for _, d := range filepath.SplitList(os.Getenv("PATH")) {
			if d != "" && !seen[d] {
				merged = append(merged, d)
				seen[d] = true
			}
		}
		env = setEnv(env, "PATH", strings.Join(merged, ":"))
	}
	env = setEnv(env, "TERM", "xterm-256color")
	return setEnv(env, "COLORTERM", "truecolor")
}
