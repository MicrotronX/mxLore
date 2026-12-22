package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"
)

// HTTPForwarder forwards a single JSON-RPC line to the mxLore MCP server over
// HTTP and returns the response line(s). It owns the MCP session id and
// transparently re-initializes a stale session (mirrors mx.Proxy.Http.pas).
type HTTPForwarder struct {
	url             string
	apiKey          string
	client          *http.Client
	sessionID       string
	protocolVersion string        // negotiated by the last initialize; "" = none yet
	connectWait     time.Duration // how long to wait for a server that is down
}

const (
	// A server restart keeps the port closed for about 20 to 40 seconds.
	connectWaitDefault = 45 * time.Second
	// Claude Code gives a server 30 seconds to start; stay below that.
	connectWaitInit = 20 * time.Second

	// Requested by reInitialize when nothing was negotiated before.
	fallbackProtocolVersion = "2024-11-05"
)

// notSent reports whether err proves that the request never left this machine:
// no connection was established, so repeating it cannot execute it twice.
func notSent(err error) bool {
	var op *net.OpError
	return errors.As(err, &op) && op.Op == "dial"
}

// protocolVersionOf returns result.protocolVersion of an initialize response,
// or "" when it is missing or not a plain date-like version.
func protocolVersionOf(response string) string {
	var m struct {
		Result struct {
			ProtocolVersion string `json:"protocolVersion"`
		} `json:"result"`
	}
	if err := json.Unmarshal([]byte(response), &m); err != nil {
		return ""
	}
	v := m.Result.ProtocolVersion
	if len(v) > 32 || strings.Trim(v, "0123456789-") != "" {
		return ""
	}
	return v
}

func (h *HTTPForwarder) rememberVersion(responses []string) {
	for _, r := range responses {
		if v := protocolVersionOf(r); v != "" {
			h.protocolVersion = v
			return
		}
	}
}

// setProtocolHeader adds MCP-Protocol-Version once a version is negotiated.
func (h *HTTPForwarder) setProtocolHeader(req *http.Request) {
	if h.protocolVersion != "" {
		req.Header.Set("MCP-Protocol-Version", h.protocolVersion)
	}
}

func responseLines(contentType, body string) []string {
	if strings.Contains(strings.ToLower(contentType), "text/event-stream") {
		return parseSSE(body)
	}
	return []string{body}
}

func NewHTTPForwarder(url, apiKey string, connTimeoutMs, readTimeoutMs int) *HTTPForwarder {
	return &HTTPForwarder{
		url:         url,
		apiKey:      apiKey,
		connectWait: connectWaitDefault,
		client: &http.Client{
			// Overall ceiling = read timeout; dial gets its own shorter budget.
			Timeout: time.Duration(readTimeoutMs) * time.Millisecond,
			Transport: &http.Transport{
				DialContext: (&net.Dialer{
					Timeout: time.Duration(connTimeoutMs) * time.Millisecond,
				}).DialContext,
				// One connection per request, like the Delphi proxy. A reused
				// connection the server has closed meanwhile fails in a way
				// that does not tell whether the request was executed.
				DisableKeepAlives: true,
			},
		},
	}
}

func (h *HTTPForwarder) buildError(id json.RawMessage, code int, message string) string {
	idVal := "null"
	if len(id) > 0 && string(id) != "null" {
		idVal = string(id)
	}
	msgBytes, _ := json.Marshal(message)
	return fmt.Sprintf(`{"jsonrpc":"2.0","id":%s,"error":{"code":%d,"message":%s}}`,
		idVal, code, string(msgBytes))
}

// parseSSE extracts the concatenated "data:" payloads from a text/event-stream
// body, one entry per SSE event (blank-line separated).
func parseSSE(body string) []string {
	lines := strings.Split(body, "\n")
	var result []string
	current := ""
	for _, ln := range lines {
		ln = strings.TrimRight(ln, "\r")
		if strings.HasPrefix(ln, "data:") {
			d := strings.TrimLeft(ln[5:], " ")
			if current != "" {
				current = current + "\n" + d
			} else {
				current = d
			}
		} else if ln == "" && current != "" {
			result = append(result, current)
			current = ""
		}
		// event:, id:, retry: lines are ignored
	}
	if current != "" {
		result = append(result, current)
	}
	return result
}

// reInitialize performs the MCP initialize + notifications/initialized
// handshake to recover from a stale session / server restart.
func (h *HTTPForwarder) reInitialize() bool {
	logMsg("INFO: Re-Initialize MCP session...")

	version := h.protocolVersion
	if version == "" {
		version = fallbackProtocolVersion
	}
	initBody := `{"jsonrpc":"2.0","id":"_reinit","method":"initialize","params":{` +
		`"protocolVersion":"` + version + `","capabilities":{},` +
		`"clientInfo":{"name":"mxMCPProxy","version":"` + proxyVersion + `"}}}`

	req, err := http.NewRequest("POST", h.url, strings.NewReader(initBody))
	if err != nil {
		logMsg("ERROR: Re-Initialize request build failed: " + err.Error())
		return false
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+h.apiKey)
	setIdentityHeaders(req)
	req.Header.Set("Accept", "application/json, text/event-stream")
	req.Header.Set("Mcp-Session-Id", "")

	resp, err := h.client.Do(req)
	if err != nil {
		logMsg("ERROR: Re-Initialize failed: " + err.Error())
		return false
	}
	body, err := io.ReadAll(resp.Body)
	resp.Body.Close()
	if err != nil {
		logMsg("ERROR: Re-Initialize failed: " + err.Error())
		return false
	}
	if !(resp.StatusCode == 200 || resp.StatusCode == 201 || resp.StatusCode == 202) {
		logMsg("ERROR: Re-Initialize failed: HTTP " + strconv.Itoa(resp.StatusCode))
		return false
	}
	if sid := resp.Header.Get("Mcp-Session-Id"); sid != "" {
		h.sessionID = sid
	}
	h.rememberVersion(responseLines(resp.Header.Get("Content-Type"), string(body)))

	// initialized notification (no response expected)
	notif := `{"jsonrpc":"2.0","method":"notifications/initialized"}`
	req2, err := http.NewRequest("POST", h.url, strings.NewReader(notif))
	if err == nil {
		req2.Header.Set("Content-Type", "application/json")
		req2.Header.Set("Authorization", "Bearer "+h.apiKey)
		setIdentityHeaders(req2)
		h.setProtocolHeader(req2)
		if h.sessionID != "" {
			req2.Header.Set("Mcp-Session-Id", h.sessionID)
		}
		if resp2, e := h.client.Do(req2); e == nil {
			_, _ = io.Copy(io.Discard, resp2.Body)
			resp2.Body.Close()
		}
	}

	logMsg("INFO: Re-Initialize OK, new session: " + h.sessionID)
	return true
}

// Forward sends one JSON-RPC line and returns the response line(s).
// newSessionID is the session id observed on the response (also stored
// internally), reported for logging/visibility.
func (h *HTTPForwarder) Forward(jsonRPCLine string) (responses []string, newSessionID string) {
	logDebug("[http] Forward entry. len=" + strconv.Itoa(len(jsonRPCLine)) + " session=" + h.sessionID)

	// Extract request id (for error responses) and method.
	var reqID json.RawMessage
	var method string
	var probe map[string]json.RawMessage
	if err := json.Unmarshal([]byte(jsonRPCLine), &probe); err == nil {
		if id, ok := probe["id"]; ok {
			reqID = id
		}
		_ = json.Unmarshal(probe["method"], &method)
	}

	wait := h.connectWait
	if method == "initialize" && wait > connectWaitInit {
		wait = connectWaitInit
	}
	start := time.Now()
	waiting := false       // server is down, repeating until wait is over
	resent := false        // repeated once after a lost connection
	reinitialized := false // repeated once after HTTP 400/404

	for {
		req, err := http.NewRequest("POST", h.url, strings.NewReader(jsonRPCLine))
		if err != nil {
			return []string{h.buildError(reqID, -32603, err.Error())}, newSessionID
		}
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("Authorization", "Bearer "+h.apiKey)
		setIdentityHeaders(req)
		req.Header.Set("Accept", "application/json, text/event-stream")
		if h.sessionID != "" {
			req.Header.Set("Mcp-Session-Id", h.sessionID)
		}
		if method != "initialize" {
			h.setProtocolHeader(req)
		}

		resp, err := h.client.Do(req)
		var body []byte
		if err == nil {
			body, err = io.ReadAll(resp.Body)
			resp.Body.Close()
		}
		if err != nil {
			if notSent(err) {
				if time.Since(start) < wait {
					if !waiting {
						logMsg(fmt.Sprintf("WARN: Server not reachable, retrying for up to %.0fs: %s",
							wait.Seconds(), err.Error()))
						waiting = true
					}
					time.Sleep(1 * time.Second)
					continue
				}
				logMsg("ERROR: Server not reachable, giving up: " + err.Error())
				return []string{h.buildError(reqID, -32000, "MCP server unreachable")}, newSessionID
			}
			// The request may have reached the server. A tool call can write,
			// so it is not repeated (RFC 9110, 9.2.2); all other MCP methods
			// can be repeated safely.
			if method != "tools/call" && !resent {
				logMsg("WARN: Connection lost, retry in 1s: " + err.Error())
				resent = true
				time.Sleep(1 * time.Second)
				continue
			}
			logMsg("ERROR: Connection lost, not repeated: " + err.Error())
			return []string{h.buildError(reqID, -32000,
				"Connection to the MCP server lost. The request may have been executed - check before repeating it.")}, newSessionID
		}
		if waiting {
			logMsg(fmt.Sprintf("INFO: Server reachable again after %.0fs", time.Since(start).Seconds()))
			waiting = false
		}

		if sid := resp.Header.Get("Mcp-Session-Id"); sid != "" {
			h.sessionID = sid
			newSessionID = sid
		}

		switch {
		case resp.StatusCode == 200 || resp.StatusCode == 201 || resp.StatusCode == 202:
			responses = responseLines(resp.Header.Get("Content-Type"), string(body))
			if method == "initialize" {
				h.rememberVersion(responses)
			}
			logDebug("[http] Forward return. result_count=" + strconv.Itoa(len(responses)) + " session=" + h.sessionID)
			return responses, newSessionID

		case resp.StatusCode == 401 || resp.StatusCode == 403:
			return []string{h.buildError(reqID, -32001, "Authentication failed")}, newSessionID

		case resp.StatusCode == 400 || resp.StatusCode == 404:
			if !reinitialized && h.reInitialize() {
				reinitialized = true
				newSessionID = h.sessionID
				logMsg("INFO: Re-Initialize successful, retry with new session")
				continue
			}
			return []string{h.buildError(reqID, -32002,
				fmt.Sprintf("Server error: HTTP %d", resp.StatusCode))}, newSessionID

		default:
			return []string{h.buildError(reqID, -32002,
				fmt.Sprintf("Server error: HTTP %d", resp.StatusCode))}, newSessionID
		}
	}
}
