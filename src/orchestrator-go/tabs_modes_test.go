package main

import (
	"bytes"
	"strings"
	"testing"
)

func replayAfter(chunks ...string) string {
	t := &Tab{viewers: map[*viewer]struct{}{}}
	for _, c := range chunks {
		t.broadcastGen([]byte(c), -1)
	}
	_, replay, _, _ := t.attach()
	return string(replay)
}

// A program sets its terminal modes once at the start. A viewer that attaches after
// that part of the output was cut must still get them, or it can neither scroll a
// full-screen program nor send it the mouse.
func TestReplayKeepsModesOfTrimmedOutput(t *testing.T) {
	frame := "\x1b[H" + strings.Repeat("x", 4000) + "\r\n"
	long := strings.Repeat(frame, 2*scrollbackMax/len(frame))
	var chunks []string
	// The start is split inside a sequence, as a read can be.
	chunks = append(chunks, "\x1b[?1049h\x1b[?10", "00h\x1b[?1003h\x1b[?1006;2004h\x1b[?25l\x1b[?1004h\x1b[?1004l")
	for i := 0; i < len(long); i += 32 * 1024 {
		chunks = append(chunks, long[i:min(i+32*1024, len(long))])
	}
	const want = "\x1b[?1049h\x1b[?1000h\x1b[?1003h\x1b[?1006h\x1b[?2004h\x1b[?25l\x1b[?1004l"
	got := replayAfter(chunks...)
	if !strings.HasPrefix(got, want) {
		t.Fatalf("replay starts with %q, want %q", got[:min(len(got), 80)], want)
	}
	if len(got) > scrollbackMax+len(want) {
		t.Fatalf("replay has %d bytes", len(got))
	}
}

// Untrimmed output still holds its own sequences and is replayed as it is.
func TestReplayUntrimmedIsUnchanged(t *testing.T) {
	const out = "\x1b[?1049hhello\x1b[?1049l"
	if got := replayAfter(out); got != out {
		t.Fatalf("replay = %q", got)
	}
}

func TestTrackModes(t *testing.T) {
	for _, c := range []struct{ name, in, want string }{
		// The order of the last change counts: 1003l after 1000h turns the mouse off.
		{"last change last", "\x1b[?1003h\x1b[?1000h\x1b[?1003l", "\x1b[?1000h\x1b[?1003l"},
		{"full reset", "\x1b[?1049h\x1bc\x1b[?25l", "\x1b[?25l"},
		{"no private mode", "\x1b[4h\x1b[31m\x1b[?1u", ""},
	} {
		if got := modePrefix(trackModes(nil, []byte(c.in))); !bytes.Equal(got, []byte(c.want)) {
			t.Errorf("%s: %q, want %q", c.name, got, c.want)
		}
	}
}

// A killed program leaves its modes set; a restart must not hand them to the next one.
func TestLeaveModes(t *testing.T) {
	tab := &Tab{viewers: map[*viewer]struct{}{}, headModes: []decMode{{"1049", true}, {"25", false}}}
	tab.broadcastGen([]byte("\x1b[?1003h\x1b[?2004h\x1b[?2004l\x1b[?7h"), -1)
	const want = "\x1b[?1049l\x1b[?25h\x1b[?1003l"
	if got := string(tab.leaveModes()); got != want {
		t.Fatalf("got %q, want %q", got, want)
	}
	tab.broadcastGen([]byte(want), -1)
	if got := tab.leaveModes(); got != nil {
		t.Fatalf("second call: %q", got)
	}
}

// Output without line breaks is cut at the start of an escape sequence, not inside one.
func TestTrimWithoutLineBreak(t *testing.T) {
	step := "\x1b[12;34Habc"
	got := replayAfter(strings.Repeat(step, scrollbackMax/len(step)+2))
	if !strings.HasPrefix(got, step) {
		t.Fatalf("replay starts with %q", got[:20])
	}
}
