package main

import (
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// claudeProjectDir returns %USERPROFILE%/.claude/projects/<encoded project path>.
func claudeProjectDir(projectPath string) string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	var b strings.Builder
	for _, r := range projectPath {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
		} else {
			b.WriteByte('-')
		}
	}
	return filepath.Join(home, ".claude", "projects", b.String())
}

// claudeSessions returns session id -> modification time of the project's .jsonl files.
func claudeSessions(projectPath string) map[string]time.Time {
	out := map[string]time.Time{}
	dir := claudeProjectDir(projectPath)
	if dir == "" {
		return out
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return out
	}
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".jsonl") {
			continue
		}
		id := strings.TrimSuffix(e.Name(), ".jsonl")
		if !sessionIDRe.MatchString(id) {
			continue
		}
		if info, err := e.Info(); err == nil {
			out[id] = info.ModTime()
		}
	}
	return out
}

var (
	entrypointRe = regexp.MustCompile(`"entrypoint":"([^"]*)"`)
	// printSessions caches transcript path -> created by "claude -p" or the Agent SDK.
	// The first entry of a transcript never changes.
	printSessions sync.Map
)

// isPrintSession reports whether a transcript was started by "claude -p" or the
// Agent SDK. The first "entrypoint" in the file tells (sdk-cli and the like); one
// that shows none counts as a normal session.
func isPrintSession(file string) bool {
	if v, ok := printSessions.Load(file); ok {
		return v.(bool)
	}
	f, err := os.Open(file)
	if err != nil {
		return false
	}
	defer f.Close()
	head, err := io.ReadAll(io.LimitReader(f, 64*1024))
	if err != nil {
		return false
	}
	m := entrypointRe.FindSubmatch(head)
	if m == nil {
		return false // possibly not written yet, so not cached
	}
	sdk := strings.HasPrefix(string(m[1]), "sdk-")
	printSessions.Store(file, sdk)
	return sdk
}

// newestSession returns the newest session written after since that is not in
// exclude. Like "claude --continue" it skips sessions created with "claude -p" or
// the Agent SDK (https://code.claude.com/docs/en/sessions).
func newestSession(projectPath string, since time.Time, exclude map[string]bool) (string, time.Time) {
	dir := claudeProjectDir(projectPath)
	var best string
	bestT := since
	for id, t := range claudeSessions(projectPath) {
		if exclude[id] || !t.After(bestT) || isPrintSession(filepath.Join(dir, id+".jsonl")) {
			continue
		}
		best, bestT = id, t
	}
	if best == "" {
		return "", time.Time{}
	}
	return best, bestT
}

// lastClaudeSession returns the newest session id not contained in exclude.
func lastClaudeSession(projectPath string, exclude map[string]bool) (string, time.Time) {
	return newestSession(projectPath, time.Time{}, exclude)
}

// currentSession returns the newest session file in projectPath that was written
// after started and is not in exclude, or "" when none was. A session a tab resumed
// but never wrote to has no such file and does not move the tab.
func currentSession(projectPath string, started time.Time, exclude map[string]bool) string {
	id, _ := newestSession(projectPath, started, exclude)
	return id
}
