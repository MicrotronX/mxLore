# Project-specific mxMCPProxy INI template

Write to `.claude/mxMCPProxy.ini` in the project directory when the user opts
into a project-scoped MCP server.

Substitute:
- `<FULL URL incl. /mcp>` — server URL the user provided; ensure it ends with `/mcp` (append if missing)
- `<API-KEY>` — user-supplied key (must start with `mxk_`)

Proxy reads only `[Server] Url|ApiKey|ConnectionTimeout|ReadTimeout`, `[Agent] Polling|PollInterval|InboxDir|WorkDir`, `[General] LogLevel`. Other keys are ignored.

```ini
[Server]
Url=<FULL URL incl. /mcp>
ApiKey=<API-KEY>

[Agent]
Polling=1
PollInterval=15
```
