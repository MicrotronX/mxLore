package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// "continue" must not start a second Claude process on a session a tab already runs.
func TestOpenSessionReturnsRunningTab(t *testing.T) {
	home := t.TempDir()
	t.Setenv("USERPROFILE", home)
	t.Setenv("HOME", home)
	p := Project{ID: "p", Path: filepath.Join(home, "proj")}
	dir := claudeProjectDir(p.Path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	const older = "11111111-1111-1111-1111-111111111111"
	const newest = "22222222-2222-2222-2222-222222222222"
	now := time.Now()
	for id, at := range map[string]time.Time{older: now.Add(-time.Hour), newest: now} {
		f := filepath.Join(dir, id+".jsonl")
		if err := os.WriteFile(f, []byte("{}\n"), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(f, at, at); err != nil {
			t.Fatal(err)
		}
	}
	s := &Server{tabs: &TabManager{tabs: []*Tab{
		{ID: "a", Mode: "resume", SessionID: older, Running: true},
		{ID: "b", Mode: "resume", SessionID: newest, Running: true},
	}}}
	for _, c := range []struct{ mode, sid, want string }{
		{"continue", "", "b"},
		{"resume", older, "a"},
	} {
		got, running, err := s.openSession(p, c.mode, c.sid)
		if err != nil || !running || got == nil || got.ID != c.want {
			t.Fatalf("%s: tab=%v running=%v err=%v, want running tab %s", c.mode, got, running, err, c.want)
		}
	}
}
