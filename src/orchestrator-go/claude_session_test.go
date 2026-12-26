package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const (
	testUserSession  = "11111111-1111-1111-1111-111111111111"
	testBatchSession = "22222222-2222-2222-2222-222222222222"
)

// writeTranscript creates a transcript of the given entrypoint, last written at at.
func writeTranscript(t *testing.T, dir, id, entrypoint string, at time.Time) {
	t.Helper()
	f := filepath.Join(dir, id+".jsonl")
	body := `{"type":"mode"}` + "\n" + `{"type":"user","entrypoint":"` + entrypoint + `"}` + "\n"
	if err := os.WriteFile(f, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(f, at, at); err != nil {
		t.Fatal(err)
	}
}

func testProject(t *testing.T) (path, dir string) {
	t.Helper()
	home := t.TempDir()
	t.Setenv("USERPROFILE", home)
	t.Setenv("HOME", home)
	path = filepath.Join(home, "proj")
	dir = claudeProjectDir(path)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	return path, dir
}

// A "claude -p" run in the project folder writes a newer transcript than the
// user's session. It must be neither the last session nor a tab's session.
func TestPrintSessionsAreSkipped(t *testing.T) {
	path, dir := testProject(t)
	now := time.Now()
	writeTranscript(t, dir, testUserSession, "cli", now.Add(-time.Minute))
	writeTranscript(t, dir, testBatchSession, "sdk-cli", now)

	if id, _ := lastClaudeSession(path, nil); id != testUserSession {
		t.Errorf("lastClaudeSession = %q, want the user's session", id)
	}
	if id := currentSession(path, now.Add(-time.Hour), nil); id != testUserSession {
		t.Errorf("currentSession = %q, want the user's session", id)
	}
	if id := currentSession(path, now.Add(-time.Second), nil); id != "" {
		t.Errorf("currentSession = %q, want none", id)
	}
}

func TestSessionReportNext(t *testing.T) {
	now := time.Now()
	start := func(id, source string) hookEvent {
		return hookEvent{Event: "SessionStart", SessionID: id, Source: source}
	}
	end := func(id, reason string) hookEvent {
		return hookEvent{Event: "SessionEnd", SessionID: id, Reason: reason}
	}
	const a, b = testUserSession, testBatchSession
	live := sessionReport{SessionID: a, Source: "startup", PID: 10, At: now}
	ended := live
	ended.Ended = true
	for _, c := range []struct {
		name      string
		from      sessionReport
		ev        hookEvent
		pid       int
		wantID    string
		wantEnded bool
		changed   bool
	}{
		{"first start", sessionReport{}, start(a, "startup"), 10, a, false, true},
		{"clear switches", live, start(b, "clear"), 10, b, false, true},
		{"end by clear is no end", live, end(a, "clear"), 10, a, false, false},
		{"end by resume is no end", live, end(a, "resume"), 10, a, false, false},
		{"exit ends", live, end(a, "prompt_input_exit"), 10, a, true, true},
		{"background fork ignored", live, start(b, "fork"), 11, a, false, false},
		{"end of another process ignored", live, end(b, "other"), 11, a, false, false},
		{"start after the end", ended, start(b, "startup"), 11, b, false, true},
		{"bad id ignored", live, start("x", "clear"), 10, a, false, false},
	} {
		got, changed := c.from.next(c.ev, c.pid, now)
		if got.SessionID != c.wantID || got.Ended != c.wantEnded || changed != c.changed {
			t.Errorf("%s: got %+v changed=%v", c.name, got, changed)
		}
	}
}

// The report decides, even when another normal session writes in the same folder.
func TestUpdateSessionUsesReport(t *testing.T) {
	path, dir := testProject(t)
	data := t.TempDir()
	store, err := LoadStore(data)
	if err != nil {
		t.Fatal(err)
	}
	m := NewTabManager(store)
	if m.hooks, err = setupSessionHooks(data, "mxlo.exe"); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	tab := &Tab{ID: "a", Mode: "new", Running: true, cwd: path, startedAt: now.Add(-time.Hour), mgr: m}
	m.tabs = []*Tab{tab}
	const other = "33333333-3333-3333-3333-333333333333"
	writeTranscript(t, dir, testUserSession, "cli", now.Add(-time.Minute))
	writeTranscript(t, dir, other, "cli", now)

	file := m.hooks.file(tab.ID)
	hook := func(body string) { runSessionHook(strings.NewReader(body), file, 10) }
	hook(`{"hook_event_name":"SessionStart","session_id":"` + testUserSession + `","source":"startup"}`)
	m.updateSession(tab)
	if tab.SessionID != testUserSession {
		t.Fatalf("session = %q, want the reported one", tab.SessionID)
	}
	// Claude ended, and one started by hand in the same shell writes its transcript.
	hook(`{"hook_event_name":"SessionEnd","session_id":"` + testUserSession + `","reason":"prompt_input_exit"}`)
	writeTranscript(t, dir, other, "cli", time.Now().Add(time.Second))
	m.updateSession(tab)
	if tab.SessionID != other {
		t.Fatalf("session = %q, want the one started by hand", tab.SessionID)
	}
}

// The orchestrator reads the report while the hook replaces it; none may get lost.
func TestSessionHookWhileReading(t *testing.T) {
	file := filepath.Join(t.TempDir(), "tab.json")
	stop, done := make(chan struct{}), make(chan struct{})
	go func() {
		defer close(done)
		for {
			select {
			case <-stop:
				return
			default:
				readSessionReport(file)
			}
		}
	}()
	for i := 0; i < 50; i++ {
		id := testUserSession
		if i%2 == 1 {
			id = testBatchSession
		}
		runSessionHook(strings.NewReader(`{"hook_event_name":"SessionStart","session_id":"`+id+`","source":"clear"}`), file, 10)
		if got := readSessionReport(file).SessionID; got != id {
			t.Errorf("report %d lost: got %q", i, got)
			break
		}
	}
	close(stop)
	<-done
}

func TestSessionHookArg(t *testing.T) {
	h := sessionHooks{settings: filepath.Join("data dir", "claude-hooks.json"), dir: "d"}
	if got := h.arg("claude"); got != " --settings "+shellQuote(h.settings) {
		t.Errorf("arg = %q", got)
	}
	if got := h.arg("claude --settings x.json"); got != "" {
		t.Errorf("own --settings: arg = %q, want none", got)
	}
	if got := (sessionHooks{}).arg("claude"); got != "" {
		t.Errorf("no hooks: arg = %q, want none", got)
	}
}

// After /exit the tab stays as a plain shell. It no longer runs the session, unless
// the user started Claude on it again by hand, which shows in a later transcript write.
func TestRunningBySessionAfterExit(t *testing.T) {
	path, dir := testProject(t)
	data := t.TempDir()
	store, err := LoadStore(data)
	if err != nil {
		t.Fatal(err)
	}
	m := NewTabManager(store)
	if m.hooks, err = setupSessionHooks(data, "mxlo.exe"); err != nil {
		t.Fatal(err)
	}
	tab := func(id string) *Tab {
		return &Tab{ID: id, Mode: "resume", SessionID: testUserSession, Running: true, cwd: path, mgr: m}
	}
	hook := func(tabID, event string) {
		runSessionHook(strings.NewReader(`{"hook_event_name":"`+event+`","session_id":"`+testUserSession+`","source":"resume","reason":"prompt_input_exit"}`), m.hooks.file(tabID), 10)
	}
	want := func(step, id string) {
		t.Helper()
		got := ""
		if r := m.RunningBySession(testUserSession); r != nil {
			got = r.ID
		}
		if got != id {
			t.Errorf("%s: tab %q, want %q", step, got, id)
		}
	}
	m.tabs = []*Tab{tab("a")}
	hook("a", "SessionStart")
	want("running", "a")
	hook("a", "SessionEnd")
	writeTranscript(t, dir, testUserSession, "cli", time.Now())
	want("after /exit", "")
	writeTranscript(t, dir, testUserSession, "cli", time.Now().Add(time.Minute))
	want("resumed by hand", "a")
	// Continued in a second tab: that one runs it, the older one is only a shell now
	// and stays one after the second tab was closed.
	b := tab("b")
	m.tabs = append(m.tabs, b)
	hook("b", "SessionStart")
	want("second tab", "b")
	m.releaseSession(testUserSession, b)
	a := m.tabs[0]
	m.updateSession(a) // a poll that was already under way
	if a.Mode != "shell" || a.SessionID != "" {
		t.Errorf("older tab: mode %q session %q, want a shell without session", a.Mode, a.SessionID)
	}
	want("second tab after release", "b")
	m.tabs = m.tabs[:1]
	want("second tab closed", "")
}

// A /clear followed by /exit between two polls: the tab must end on the new session.
func TestUpdateSessionClearThenExit(t *testing.T) {
	path, dir := testProject(t)
	data := t.TempDir()
	store, err := LoadStore(data)
	if err != nil {
		t.Fatal(err)
	}
	m := NewTabManager(store)
	if m.hooks, err = setupSessionHooks(data, "mxlo.exe"); err != nil {
		t.Fatal(err)
	}
	const next = "33333333-3333-3333-3333-333333333333"
	tab := &Tab{ID: "a", Mode: "resume", SessionID: testUserSession, Running: true, cwd: path, mgr: m}
	m.tabs = []*Tab{tab}
	writeTranscript(t, dir, next, "cli", time.Now().Add(-time.Second))
	for _, ev := range []string{
		`{"hook_event_name":"SessionStart","session_id":"` + next + `","source":"clear"}`,
		`{"hook_event_name":"SessionEnd","session_id":"` + next + `","reason":"prompt_input_exit"}`,
	} {
		runSessionHook(strings.NewReader(ev), m.hooks.file("a"), 10)
	}
	m.updateSession(tab)
	if tab.SessionID != next {
		t.Errorf("session = %q, want the one after /clear", tab.SessionID)
	}
}
