package main

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

type seenReq struct{ method, asked, header string }

// mcpStub answers like the mxLore server. handle may take over a request by
// returning true.
func mcpStub(t *testing.T, seen *[]seenReq, answer string,
	handle func(w http.ResponseWriter, method string, n int) bool) *httptest.Server {
	t.Helper()
	count := map[string]int{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		var m struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
			Params struct {
				ProtocolVersion string `json:"protocolVersion"`
			} `json:"params"`
		}
		_ = json.Unmarshal(body, &m)
		hdr := "-"
		if v, ok := r.Header["Mcp-Protocol-Version"]; ok {
			hdr = v[0]
		}
		*seen = append(*seen, seenReq{m.Method, m.Params.ProtocolVersion, hdr})
		count[m.Method]++
		if handle != nil && handle(w, m.Method, count[m.Method]) {
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch {
		case m.Method == "initialize":
			v := answer
			if v == "" {
				v = m.Params.ProtocolVersion
			}
			_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":`+string(m.ID)+`,"result":{"protocolVersion":"`+v+`"}}`)
		case len(m.ID) == 0:
			w.WriteHeader(202)
		default:
			_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":`+string(m.ID)+`,"result":{}}`)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

func dropConnection(w http.ResponseWriter) {
	c, _, _ := w.(http.Hijacker).Hijack()
	_ = c.Close()
}

const (
	initLine = `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25"}}`
	listLine = `{"jsonrpc":"2.0","id":2,"method":"tools/list"}`
	callLine = `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"mx_create_doc"}}`
)

func checkSeen(t *testing.T, got, want []seenReq) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("got %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("request %d: got %v, want %v", i, got[i], want[i])
		}
	}
}

func TestNegotiatedVersionIsSent(t *testing.T) {
	t.Parallel()
	var seen []seenReq
	f := NewHTTPForwarder(mcpStub(t, &seen, "", nil).URL, "k", 1000, 5000)
	f.Forward(initLine)
	f.Forward(listLine)
	checkSeen(t, seen, []seenReq{
		{"initialize", "2025-11-25", "-"}, {"tools/list", "", "2025-11-25"}})
}

func TestNoHeaderWithoutNegotiation(t *testing.T) {
	t.Parallel()
	var seen []seenReq
	f := NewHTTPForwarder(mcpStub(t, &seen, "", nil).URL, "k", 1000, 5000)
	f.Forward(listLine)
	checkSeen(t, seen, []seenReq{{"tools/list", "", "-"}})
}

func TestReinitializeUsesNewVersion(t *testing.T) {
	t.Parallel()
	var seen []seenReq
	srv := mcpStub(t, &seen, "", func(w http.ResponseWriter, m string, n int) bool {
		if m == "initialize" && n == 2 {
			_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":"_reinit","result":{"protocolVersion":"2025-06-18"}}`)
			return true
		}
		if m == "tools/list" && n == 1 {
			w.WriteHeader(400)
			return true
		}
		return false
	})
	f := NewHTTPForwarder(srv.URL, "k", 1000, 5000)
	f.Forward(initLine)
	f.Forward(listLine)
	checkSeen(t, seen, []seenReq{
		{"initialize", "2025-11-25", "-"},
		{"tools/list", "", "2025-11-25"},
		{"initialize", "2025-11-25", "-"},
		{"notifications/initialized", "", "2025-06-18"},
		{"tools/list", "", "2025-06-18"}})
}

func TestPermanent400DoesNotLoop(t *testing.T) {
	t.Parallel()
	var seen []seenReq
	srv := mcpStub(t, &seen, "", func(w http.ResponseWriter, m string, n int) bool {
		if m == "tools/list" {
			w.WriteHeader(400)
			return true
		}
		return false
	})
	r, _ := NewHTTPForwarder(srv.URL, "k", 1000, 5000).Forward(listLine)
	checkSeen(t, seen, []seenReq{
		{"tools/list", "", "-"}, {"initialize", "2024-11-05", "-"},
		{"notifications/initialized", "", "2024-11-05"}, {"tools/list", "", "2024-11-05"}})
	if len(r) != 1 || !strings.Contains(r[0], "HTTP 400") {
		t.Errorf("got %v", r)
	}
}

func TestToolCallIsNotRepeatedAfterDrop(t *testing.T) {
	t.Parallel()
	var seen []seenReq
	srv := mcpStub(t, &seen, "", func(w http.ResponseWriter, m string, n int) bool {
		dropConnection(w)
		return true
	})
	r, _ := NewHTTPForwarder(srv.URL, "k", 1000, 5000).Forward(callLine)
	if len(seen) != 1 {
		t.Errorf("tool call sent %d times, want 1", len(seen))
	}
	if len(r) != 1 || !strings.Contains(r[0], "may have been executed") {
		t.Errorf("got %v", r)
	}
}

func TestTruncatedAnswerIsAnError(t *testing.T) {
	t.Parallel()
	var seen []seenReq
	srv := mcpStub(t, &seen, "", func(w http.ResponseWriter, m string, n int) bool {
		w.Header().Set("Content-Length", "500")
		_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":3,"res`)
		w.(http.Flusher).Flush()
		dropConnection(w)
		return true
	})
	r, _ := NewHTTPForwarder(srv.URL, "k", 1000, 5000).Forward(callLine)
	if len(seen) != 1 || len(r) != 1 || !strings.Contains(r[0], "may have been executed") {
		t.Errorf("seen %v, got %v", seen, r)
	}
}

func TestListIsRepeatedOnceAfterDrop(t *testing.T) {
	t.Parallel()
	var seen []seenReq
	srv := mcpStub(t, &seen, "", func(w http.ResponseWriter, m string, n int) bool {
		if n == 1 {
			dropConnection(w)
			return true
		}
		return false
	})
	r, _ := NewHTTPForwarder(srv.URL, "k", 1000, 5000).Forward(listLine)
	if len(seen) != 2 || len(r) != 1 || !strings.Contains(r[0], `"result"`) {
		t.Errorf("seen %v, got %v", seen, r)
	}
}

// The server restart: nothing listens for a few seconds, then it is back.
func TestToolCallWaitsForRestart(t *testing.T) {
	t.Parallel()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().String()
	_ = l.Close()
	calls := 0
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		_, _ = io.WriteString(w, `{"jsonrpc":"2.0","id":3,"result":{}}`)
	})}
	defer srv.Close()
	go func() {
		time.Sleep(3 * time.Second)
		if l2, e := net.Listen("tcp", addr); e == nil {
			_ = srv.Serve(l2)
		}
	}()
	r, _ := NewHTTPForwarder("http://"+addr, "k", 1000, 5000).Forward(callLine)
	if calls != 1 || len(r) != 1 || !strings.Contains(r[0], `"result"`) {
		t.Errorf("calls %d, got %v", calls, r)
	}
}

func TestUnreachableServerGivesUp(t *testing.T) {
	t.Parallel()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := l.Addr().String()
	_ = l.Close()
	f := NewHTTPForwarder("http://"+addr, "k", 1000, 5000)
	f.connectWait = 2 * time.Second
	r, _ := f.Forward(callLine)
	if len(r) != 1 || !strings.Contains(r[0], "MCP server unreachable") {
		t.Errorf("got %v", r)
	}
}
