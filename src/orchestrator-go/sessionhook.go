package main

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Claude Code itself reports which session a tab runs: mxLO starts it with
// --settings <data>/claude-hooks.json, which adds a SessionStart and a SessionEnd
// hook (https://code.claude.com/docs/en/hooks). Both run this EXE as
// "mxLoreOrchestrator session-hook", which records the session in the file named by
// sessionFileEnv. Hooks from --settings are added to the user's own hooks, and a
// Claude process started inside the tab does not get them.

const (
	sessionHookArg = "session-hook"
	sessionFileEnv = "MXLO_SESSION_FILE"
)

// sessionReport is what the hook last recorded for a tab.
type sessionReport struct {
	SessionID string    `json:"sessionId"`
	Source    string    `json:"source"`          // SessionStart source: startup, resume, clear, compact, fork
	PID       int       `json:"pid"`             // the Claude process that ran the hook
	Ended     bool      `json:"ended,omitempty"` // that process ended its session and exited
	At        time.Time `json:"at"`
}

type hookEvent struct {
	Event     string `json:"hook_event_name"`
	SessionID string `json:"session_id"`
	Source    string `json:"source"`
	Reason    string `json:"reason"`
}

// next returns the report after ev from Claude process pid, and whether it changed.
// While one process runs the tab, others are ignored: a background copy made with
// /fork may carry the same hooks.
func (r sessionReport) next(ev hookEvent, pid int, now time.Time) (sessionReport, bool) {
	if !sessionIDRe.MatchString(ev.SessionID) {
		return r, false
	}
	live := r.SessionID != "" && !r.Ended
	switch ev.Event {
	case "SessionStart":
		if live && r.PID != pid {
			return r, false
		}
		return sessionReport{SessionID: ev.SessionID, Source: ev.Source, PID: pid, At: now}, true
	case "SessionEnd":
		// clear and resume switch the session inside the running process; the
		// SessionStart that follows reports the new one.
		if !live || r.PID != pid || ev.Reason == "clear" || ev.Reason == "resume" {
			return r, false
		}
		r.Ended, r.At = true, now
		return r, true
	}
	return r, false
}

func readSessionReport(file string) (r sessionReport) {
	if b, err := os.ReadFile(file); err != nil || json.Unmarshal(b, &r) != nil {
		return sessionReport{}
	}
	return r
}

// runSessionHook handles one hook call. It never fails and prints nothing, because
// Claude Code shows hook errors to the user and adds SessionStart output to the context.
func runSessionHook(in io.Reader, file string, pid int) {
	var ev hookEvent
	if file == "" || json.NewDecoder(in).Decode(&ev) != nil {
		return
	}
	r, changed := readSessionReport(file).next(ev, pid, time.Now())
	if !changed {
		return
	}
	b, err := json.Marshal(r)
	if err != nil {
		return
	}
	// Rename, so the orchestrator never reads a half-written file.
	tmp := file + ".tmp"
	if os.WriteFile(tmp, b, 0o600) != nil {
		return
	}
	// Windows refuses the rename while the orchestrator has the file open for reading.
	for i := 0; i < 50 && os.Rename(tmp, file) != nil; i++ {
		time.Sleep(20 * time.Millisecond)
	}
}

// sessionHooks is where the hook settings and the per-tab reports live. The zero
// value means no hooks; tabs then fall back to the transcript files.
type sessionHooks struct {
	settings string
	dir      string
}

// setupSessionHooks writes the settings file for this EXE and creates the report folder.
func setupSessionHooks(dataDir, exe string) (sessionHooks, error) {
	// Claude resolves the paths in the project folder, so they must be absolute.
	dataDir, err := filepath.Abs(dataDir)
	if err != nil {
		return sessionHooks{}, err
	}
	h := sessionHooks{settings: filepath.Join(dataDir, "claude-hooks.json"), dir: filepath.Join(dataDir, "tab-sessions")}
	if err := os.MkdirAll(h.dir, 0o700); err != nil {
		return sessionHooks{}, err
	}
	// With "args" Claude Code spawns the EXE directly, without a shell.
	entry := []any{map[string]any{"hooks": []any{map[string]any{
		"type": "command", "command": exe, "args": []string{sessionHookArg}, "timeout": 5,
	}}}}
	b, err := json.MarshalIndent(map[string]any{"hooks": map[string]any{"SessionStart": entry, "SessionEnd": entry}}, "", "  ")
	if err != nil {
		return sessionHooks{}, err
	}
	if err := os.WriteFile(h.settings, b, 0o600); err != nil {
		return sessionHooks{}, err
	}
	return h, nil
}

// arg returns the claude argument that adds the hooks, with leading blank. A claude
// command that brings its own --settings is left alone.
func (h sessionHooks) arg(claudeCmd string) string {
	if h.settings == "" || strings.Contains(claudeCmd, "--settings") {
		return ""
	}
	return " --settings " + shellQuote(h.settings)
}

func (h sessionHooks) file(tabID string) string {
	if h.dir == "" {
		return ""
	}
	return filepath.Join(h.dir, tabID+".json")
}
