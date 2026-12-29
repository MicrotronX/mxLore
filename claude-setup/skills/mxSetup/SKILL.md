---
name: mxSetup
description: This skill should be used when a developer sets up mxLore on a new PC, runs a fresh Claude Code install, updates the global mx-rules block in ~/.claude/CLAUDE.md, refreshes skills/hooks from GitHub, or reinstalls the mxMCPProxy. Triggers "neuer PC", "fresh install", "onboard me", "/mxSetup", "update mx-rules", "mx-rules block veraltet", "reinstall proxy", "skills aktualisieren".
user-invocable: true
allowed-tools: Read, Write, Edit, Bash, Glob, Grep
argument-hint: "<api-key> | --update | --update-rules | --update-proxy | --with-superpowers | --with-no-ai-coauthor"
---

# /mxSetup — Developer Onboarding (~30 seconds)

> AI-Steno: !=forbidden →=use ⚡=critical ?=ask
> ⚡ **!Python !jq !sed for file operations.** Only Write/Read/Edit tools + Bash for `claude mcp` and `curl`.
> ⚡ **Bash: Single-line.** !Multi-line !Heredocs !Newlines in commands.

## When to trigger this skill
- `claude mcp list` returns empty or lacks `mxai-knowledge`
- `mxMCPProxy` binary (`.exe` on Windows) missing or version mismatch vs server
- mx-rules marker block in `~/.claude/CLAUDE.md` outdated or missing
- New PC / fresh Claude Code install
- User says "/mxSetup", "onboard me", or "neuer PC"
- Skills folder out of date (upstream updates in `MicrotronX/mxLore-skills`)

## Prerequisites
- **Required CLI tools:** `curl`, `unzip`, `claude` (Claude Code CLI). Git-Bash on Windows includes curl+unzip.
- **Node.js** — Recommended. Required for 10 of 11 hook registrations (Orchestrate, Recall-Gate, Knowledge-Gate, Recall-Outcome, env-guard). Without Node.js the session runs with limited functionality (no state tracking, no Recall-Gate). Installation: https://nodejs.org/

## First Installation (with API key)

### Phase 1: MCP Connection

1. Check `claude mcp list` → already has `mxai-knowledge`? → "Use `--update`"
2. ?user: "Server URL? (e.g. http://localhost:8080/mcp)"
   - URL must end with `/mcp`
3. Register MCP:
```bash
claude mcp add -s user --transport http mxai-knowledge "<SERVER-URL>" --header "Authorization: Bearer <API-KEY>"
```
4. ⚡ Tools deferred? → load first per `~/.claude/skills/_shared/mcp-tools-load.md` (tool-missing ≠ server-down). `mx_ping()` → Success? Note admin_port. Error? → Abort.

### Phase 2: Install Skills from GitHub (~5 seconds)

⚡ **EXACT URL — DO NOT invent!** Source: `MicrotronX/mxLore-skills` (GitHub). !mxai-org !mxai-tech !other repos.

Downloads the zip, extracts skills into `~/.claude/skills/`, hooks into `~/.claude/hooks/`, reference into `~/.claude/reference/`, stamps the bundle's `setup-version.json` into `~/.claude/setup-version.json` (client-side version tracking — `mx_session_start` reports it for the admin session view), and stages `CLAUDE.md` as `~/.claude/mxLore-skills-CLAUDE.md` for Phase 5c. Version and checksum come from the `mx_ping` response, never from GitHub or from memory; field missing → leave the value empty:
```bash
SETUP_VERSION="<setup_version>" SETUP_SHA256="<setup_sha256>" \
bash ~/.claude/skills/mxSetup/scripts/install-skills.sh
```

⚡ **Exit codes of `install-skills.sh` and `install-proxy.sh`:**
- `4` = the server sent no checksum, nothing was installed. AskUserQuestion: "The mxLore server sent no checksum for <skill package | proxy>. Install it unverified?" with options `Do not install (Recommended)` | `Install unverified`. Only on the second answer run the same command again with `ALLOW_UNVERIFIED=1` in front. !set it without that answer, !reuse an answer for the other script or for a later run.
- `3` = checksum mismatch or unsafe zip, nothing was installed. STOP, show the message, !retry, never set `ALLOW_UNVERIFIED`. The file differs from the one the server approved: tell the user to ask the server admin (wrong `SetupSha256`, or a manipulated download).
- Report "verified" or "NOT VERIFIED" from the script output in Phase 6.

Phase 2+3 may run in parallel (independent downloads); Phase 4+5 remain sequential.

⚡ **Scope limit:** `install-skills.sh` copies hook FILES into `~/.claude/hooks/` but does **NOT** modify `~/.claude/settings.json`. Hook **registration** (`PreToolUse` / `PostToolUse` / `Stop` / etc. entries) happens in Phase 5b below — running `install-skills.sh` standalone leaves hook files on disk but inactive until settings.json is updated.

Default source = release file `setup-<version>` of the version the server names. Optional: `REPO_REF=<branch|tag>` in front installs that source archive instead (branch tried first, then tag); it needs a matching `SETUP_SHA256` or the exit-code-4 question like everything else.

⚡ !PowerShell !Invoke-WebRequest — always use curl+unzip in Bash (works everywhere).

### Phase 3: Install Proxy (cross-platform: Windows / macOS arm64 / macOS Intel)

1. **Collect download URLs** from the mx_ping response (the install script picks the right one by `uname` — you just forward all candidates):
   - `proxy_download_url` (+ `proxy_sha256`) — Windows, server-hosted Delphi proxy. Set when `admin_port > 0`.
   - `proxy_download_url_darwin_arm64` — macOS Apple Silicon (+ `proxy_sha256_darwin_arm64` when the server delivers it itself; without it the URL is the GitHub fallback).
   - `proxy_download_url_darwin_amd64` — macOS Intel (+ `proxy_sha256_darwin_amd64`, same rule).
   - If none of these are present in mx_ping: warning, skip proxy install.
2. Run the installer once with the candidates as env vars. It detects the platform via `uname`, installs to `~/.claude/mxMCPProxy.exe` (Windows) or `~/.claude/mxMCPProxy` (macOS, executable bit set), and verifies the SHA256. No checksum → exit 4, see the exit codes in Phase 2:
```bash
PROXY_URL="<proxy_download_url>" \
EXPECTED_SHA256="<proxy_sha256 or empty>" \
PROXY_URL_DARWIN_ARM64="<proxy_download_url_darwin_arm64 or omit>" \
EXPECTED_SHA256_DARWIN_ARM64="<proxy_sha256_darwin_arm64 or empty>" \
PROXY_URL_DARWIN_AMD64="<proxy_download_url_darwin_amd64 or omit>" \
EXPECTED_SHA256_DARWIN_AMD64="<proxy_sha256_darwin_amd64 or empty>" \
bash ~/.claude/skills/mxSetup/scripts/install-proxy.sh
```
3. Create proxy INI (Write tool → `~/.claude/mxMCPProxy.ini`):
```ini
[Server]
Url=<SERVER-URL>
ApiKey=<API-KEY>
ConnectionTimeout=10000
ReadTimeout=120000

[Agent]
Polling=1
PollInterval=15
```
4. **Orchestrator (opt-in, Windows + macOS Apple Silicon).** Gate per `uname -s`: MINGW/MSYS/CYGWIN → mx_ping must have `orchestrator_download_url` AND `orchestrator_sha256`; Darwin on Apple Silicon (`uname -m` = arm64, or `sysctl -n hw.optional.arm64` = 1 under Rosetta; Intel Mac → skip silently) → mx_ping must have `orchestrator_download_url_darwin_arm64` AND `orchestrator_sha256_darwin_arm64` (older server: fields missing); anything else or fields missing → skip silently (no message). AskUserQuestion once: "Use the mxLore Orchestrator web UI for Claude Code tabs?" No → skip. Yes → macOS:
```bash
ORCH_URL="<orchestrator_download_url_darwin_arm64>" ORCH_SHA256="<orchestrator_sha256_darwin_arm64>" \
bash ~/.claude/skills/mxSetup/scripts/install-orchestrator.sh
```
   macOS script: Intel Mac → "not supported" message, exit 2. Else downloads via curl → `.new`, SHA256 check, `chmod 755`, rename into `~/.claude/mxLoreOrchestrator`, then builds `~/Applications/mxLore Orchestrator.app` (no Terminal window, log `~/Library/Logs/mxLoreOrchestrator.log`) and a Desktop link to it without asking. Tell the user: start = double-click "mxLore Orchestrator" on the Desktop, open https://localhost:8443; first sign-in = setup code from `~/Library/Application Support/mxLoreOrchestrator/setup-code.txt` + an mxLore key, then 2FA setup. Windows:
```bash
ORCH_URL="<orchestrator_download_url>" ORCH_SHA256="<orchestrator_sha256>" \
ORCH_FILES="<name>=<sha256> ..." \
bash ~/.claude/skills/mxSetup/scripts/install-orchestrator.sh
```
   ⚡ `ORCH_FILES` = every pair of mx_ping `orchestrator_files` (conpty.dll, OpenConsole.exe, THIRD-PARTY-NOTICES.txt), space-separated; field missing (older server) → `ORCH_FILES=""`. !omit it when present: without conpty.dll the orchestrator silently uses the Windows ConPTY. Script: downloads every changed file → `.new`, SHA256 check (mismatch → all `.new` deleted, warn, abort this step only), then existing file → `.old`, `.new` into `~/.claude/`; leftover `.old` deleted when unlocked. Then ask: desktop shortcut? Yes →
```bash
powershell -NoProfile -Command '$s=(New-Object -ComObject WScript.Shell).CreateShortcut([Environment]::GetFolderPath("Desktop")+"\mxLore Orchestrator.lnk");$s.TargetPath="$env:USERPROFILE\.claude\mxLoreOrchestrator.exe";$s.Save()'
```
   Tell the user: start = run the exe (no service), open https://localhost:8443; first sign-in = setup code from `%LOCALAPPDATA%\mxLoreOrchestrator\setup-code.txt` + an mxLore key, then 2FA setup.

### Phase 4: Switch MCP to Proxy

The installed binary is `~/.claude/mxMCPProxy.exe` (Windows) or `~/.claude/mxMCPProxy` (macOS) — use the matching path:
```bash
claude mcp remove mxai-knowledge -s user
# Windows:
claude mcp add -s user mxai-knowledge -- "<HOME>/.claude/mxMCPProxy.exe"
# macOS:
claude mcp add -s user mxai-knowledge -- "$HOME/.claude/mxMCPProxy"
```
`mx_ping()` → Success? Continue. Error? Offer HTTP fallback.

### Phase 5: Config

⚡ Read `~/.claude/settings.json` with Read tool, then extend via Edit tool. !Delete/overwrite existing entries. Only add missing ones.

**5a. Permissions** — Add the following to `permissions.allow` (if not present):
```json
"mcp__mxai-knowledge__*",
"Skill(mxSave)",
"Skill(mxDecision)",
"Skill(mxPlan)",
"Skill(mxSpec)",
"Skill(mxDesignChecker)",
"Skill(mxBugChecker)"
```

**5a-Deny. Path guards** — Add to `permissions.deny` (create the array if it does not exist yet):
```json
"Read(**/__history/**)",
"Read(**/__recovery/**)",
"Read(**/*.~*~)",
"Read(//**/.env)",
"Read(//**/*.env)",
"Read(//**/.env.*)"
```
⚡ **.env guard (last three, `//**/` = absolute, whole filesystem — not cwd-relative like the IDE patterns; verified live 2026-08-20: `**/.env` left a `.env` outside the project readable).** `.env` files carry secrets; the deny keeps every value out of the context window (Read, Grep, `@file`, and the shell file commands Claude Code recognises — `cat`/`head`/`tail`/`sed`/`awk` were all blocked in the live test). Interpreters (`python -c`, `node -e`, `php -r`), `source`, `while read`, redirects are NOT intercepted by the deny — that is what the `env-guard.js` PreToolUse hook in 5b is for. Key-name / value-length diagnostics stay possible ONLY through `bash ~/.claude/hooks/env-keys.sh <file> [--cmp KEY_A KEY_B]` (allow-listed by the hook): names yes, values never. `.env.example` is caught as well — accepted: it holds no values, and its key names remain readable via the helper. ⚡ Side effect (verified live): Claude Code couples `Write`/`Edit` to a Read deny, so `.env` files can no longer be created or edited with those tools either — creating/appending goes through `echo 'KEY=' >> x.env` / `printf … > x.env`, which the hook allows as long as nothing before the `>` reads an .env.

The first three keep the Delphi IDE's revision backups (`Unit1.pas.~235~`, `__recovery\`) out of context: a stale revision still compiles, so quoting it as current silently reverts already-fixed logic. Covers the `Read` tool plus — best-effort, per the permissions docs — Grep, Glob, `@file` mentions and the Bash file commands Claude Code recognises (`cat`, `head`, `tail`, `sed`); **not** arbitrary subprocesses. ⚡ For the IDE patterns use the cwd-relative `**/…` form shown above, not a single leading slash — in user settings `Read(/__history/**)` resolves against `~/.claude/`, not against the project. Inert on non-Delphi machines (the patterns simply never match). Rationale → `reference/delphi.md` → "IDE artefacts are not source".

**5b-Retired. Retired hooks** — hooks this bundle shipped once and has since withdrawn. Derived from this list ONLY, never from a glob (a glob would also catch a private hook of the same shape):

| Hook file | Retired | Reason |
|---|---|---|
| `agent_inbox_check.sh` | 2026-09-07 | Replaced by mxMCPProxy >= 1.0.9 session-inbox delivery (`CLAUDE_CODE_MESSAGING_SOCKET`) — the client-side file-buffer watcher is dead. |
| `orchestrate-step-check.js` | 2026-10-07 | Stop hook: plain stdout with exit 0 never reaches the model, so the step prompt was dead text on every turn. The active step is already shown per prompt by `orchestrate-status.js`. |

On every `--update` run (and on a fresh install, where it is a no-op): for each entry in this list, remove any `settings.json` hook entry (in ANY event block — `SessionStart`, `UserPromptSubmit`, etc.) whose `command` references that file, then delete `~/.claude/hooks/<file>` if present (`install-skills.sh` only reports these files, it never deletes them, so file and registration go away together after the proxy step). Remove only that `{type, command, …}` object; if its group's `hooks` array is then empty, remove the group; if the event array is then empty, remove the event key. Never touch other entries.

**5b. Hooks** — Check each hook block. If entry missing, add it. If present, do not duplicate. Skip rows marked opt-in in the table (they belong to their `--with-…` flag).
⚡ **Timeout unit = seconds.** Values come from `references/hooks-table.md` (30 for the two SessionStart hooks, 10 for the rest; PreCompact none). On `--update`, an existing entry of a hook this bundle ships whose `timeout` is >= 1000 (old millisecond values: 2000 = 33 min) → set it to the table value. Touch only the `timeout` field of bundle hooks, nothing else.

⚡ **Node.js check BEFORE hook installation:**
```bash
node --version 2>/dev/null
```
If `node` not found: show warning:
> "Node.js not found. 10 of 11 hook registrations (Orchestrate, Recall-Gate, Knowledge-Gate, Recall-Outcome, env-guard) will not work without Node.js. Session runs with limited functionality (no state tracking, no Recall-Gate). Installation: https://nodejs.org/"
→ Only install Bash hooks, skip JS hooks (including PreCompact, see below).

Hooks table (Event → hooks → Requires) — see `references/hooks-table.md` for details.
⚡ Load-bearing: without Node.js, 10 of 11 hook registrations degrade (see references file).

**5b-StatusLine** — Add `statusLine` block at top level of settings.json (NOT inside `hooks`):
```json
"statusLine": {
  "type": "command",
  "command": "bash ~/.claude/hooks/statusline-command.sh"
}
```
Shows: `<slug> | <model> | <context%> | <$cost> | <tasks>`. Reads slug from `CLAUDE.md` (`**Slug:**` line, accepts both backticked and plain format). ⚡ Legacy path `~/.claude/statusline-command.sh` (pre-2026-04): delete it and ensure command points to `~/.claude/hooks/statusline-command.sh` — all hooks live under `~/.claude/hooks/` for consistency.

**PreCompact (command hook)** — Install under `hooks.PreCompact` (merge, do not replace; skip an entry whose `command` already exists; idempotent):
```json
"PreCompact": [
  {"matcher":"manual","hooks":[{"type":"command","command":"node ~/.claude/hooks/orchestrate-precompact.js --manual"}]}
]
```
Manual `/compact` with unsaved work is blocked once ("run /mxSave first"); auto compact is not hooked (PreCompact output cannot reach the model: `systemMessage` is user-only, no `hookSpecificOutput`). **PostCompact: do NOT install** (cannot inject context; SessionStart `source=compact` re-briefs). See `references/dormant-precompact.md`.

**5c. CLAUDE.md** — Use `~/.claude/mxLore-skills-CLAUDE.md` (saved in Phase 2). Three-branch merge logic (no file / marker present / marker absent) — see `references/claude-md-merge.md` for details. Afterwards: `rm ~/.claude/mxLore-skills-CLAUDE.md`.

**5d. Legacy agent-inbox buffer — remove, do not create.** Proxies before 1.0.9 mirrored pending agent messages into `~/.claude/agent_inbox/agent_inbox_<slug>.json` for the (now retired) hook. With proxy >= 1.0.9 the directory is dead weight: every message still pending on the server is delivered again by the new proxy through the session inbox, and every acked one is gone already — there is nothing to drain. After Phase 3 confirmed the proxy is >= 1.0.9: `rm -rf ~/.claude/agent_inbox`. Never run this while a proxy older than 1.0.9 is still registered (ordering rule below).

**5e. Duplicate claude.ai connector.** If `claude mcp list` shows BOTH the `mxai-knowledge` proxy entry AND an account-managed claude.ai connector for the same server (typically named `mxai knowledge web`), every tool exists twice and the connector bypasses the proxy (no session-inbox delivery, no agent polling). The CLI cannot remove an account-managed connector (`claude mcp remove` answers "No MCP server named … in user scope"), so print a warning with the manual step: disable or remove the connector in claude.ai → Settings → Connectors, then restart Claude Code.

**5f. Claude Code telemetry (ask once, opt-in).** Two variables in the `env` block of `~/.claude/settings.json` stop usage metrics (`DISABLE_TELEMETRY`) and error reports (`DISABLE_ERROR_REPORTING`). They do not stop other traffic such as model requests or `/feedback`. Docs: code.claude.com/docs/en/data-usage and /env-vars.
1. Check version and environment:
```bash
claude --version
for v in DISABLE_TELEMETRY DISABLE_ERROR_REPORTING DO_NOT_TRACK CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC; do
  if [ -n "$(printenv "$v")" ]; then echo "$v set"; else echo "$v unset"; fi
done
```
   Version below 2.1.248 → do not ask, change nothing, report `not asked (update Claude Code first)`: with telemetry off, older versions have no messaging between local sessions, and the proxy delivers agent messages through it.
   A variable counts as decided if its key exists in the `env` block (any value, also empty) or the check printed `set`. `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` set decides both. `DO_NOT_TRACK` with a true value (`1`) decides `DISABLE_TELEMETRY` only. Both decided → no question, no change.
2. Else AskUserQuestion: "Turn off Claude Code usage metrics and error reports on this machine? Prompts and files still go to Anthropic, the model runs there. Side effect: some features that depend on feature flags can stop working, e.g. channels." Options `Turn off` | `Leave as is`. !choose for the user; no answer possible (unattended run) → change nothing, report `not asked`.
3. Write only the undecided keys, create `env` if absent, !touch other keys: `Turn off` → `"1"`, `Leave as is` → `""` (an empty value means "not set" to Claude Code and records the answer, so later runs do not ask again). ⚡ Never write `"0"`: any non-empty value switches the reporting off.
4. Takes full effect after a restart of every Claude Code session. To change the answer later: edit the two values, or delete both keys to be asked again on the next `--update`.
5. Phase 6 reports metrics and error reports separately: `OFF` = non-empty value (also `"0"`) or covered by one of the two wider variables, `ON` = empty or missing. Add `(your choice)` only if the question was answered in this run, `(not asked)` if it was skipped.

### Phase 6: Done

```
=== mxLore Setup Complete ===

| Component | Status |
|-----------|--------|
| MCP | Connected (<URL>) |
| Skills | X installed |
| Hooks | Y installed |
| Proxy | OK / MISSING |
| Proxy >= 1.0.9 (session-inbox delivery) | OK / OUTDATED |
| Retired hooks absent | OK / FOUND |
| Legacy agent_inbox dir absent | OK / REMOVED / SKIPPED (proxy < 1.0.9) |
| claude.ai connector duplicate | NONE / WARN (remove in claude.ai) |
| Claude Code usage metrics | OFF / ON (see 5f) |
| Claude Code error reports | OFF / ON (see 5f) |
| CLAUDE.md | OK |

Next steps:
1. Restart Claude Code
2. Switch to project directory
3. Run /mxInitProject

Optional: /mxSetup --with-superpowers installs the superpowers bridge plugin
(enhanced brainstorming / plan-execution rigour) — not required, mx*-skills run standalone.
Optional: /mxSetup --with-no-ai-coauthor blocks AI co-author trailers in git/gh/svn
commit, tag and PR text.
```

### Final verification checklist
- For every file in the 5b-Retired table: `grep <file> ~/.claude/settings.json` → must be empty, and `~/.claude/hooks/<file>` → must not exist.
- `grep '"timeout": [0-9]\{4,\}' ~/.claude/settings.json` → must be empty for bundle hooks (seconds, not ms).
- `~/.claude/agent_inbox/` → must not exist once the proxy is >= 1.0.9.
- `claude mcp list` → exactly one entry for the mxLore server (the proxy); a claude.ai connector next to it is a WARN, not a pass.

## Update Modes

### `--update` (full refresh)
Runs, in this order: Phase 2 (skills + hooks + reference from GitHub), the proxy version-check (same flow as Phase 3, download only if version differs), Phase 5 (config + `~/.claude/CLAUDE.md` mx-rules marker block, including 5b-Retired and the 5f question if still undecided), and the orchestrator refresh: same mx_ping/platform gate as Phase 3 step 4, `MODE=update` + same env per platform → script updates only if `~/.claude/mxLoreOrchestrator.exe` (Windows) / `~/.claude/mxLoreOrchestrator` (macOS) exists AND its SHA256 differs; not installed → skip, !ask again. !kill the running orchestrator (terminal sessions die) — exit 0 → tell the user to restart it. Use after upstream `mxLore-skills` changes or when several things are out of date.

⚡ **Ordering: proxy before retired-hook removal.** `mx_ping` exposes proxy *download URLs* (`proxy_download_url`, `proxy_download_url_darwin_arm64`, `proxy_download_url_darwin_amd64` — see Phase 3), NOT a version number to diff against the locally installed proxy, so an installed-vs-server version compare is not currently possible from `mx_ping` alone. Given that gap, treat the installed proxy as potentially older than 1.0.9 by default: run Phase 3 (proxy update) BEFORE Phase 5b-Retired (hook removal) in every `--update`. Reason: a proxy older than 1.0.9 still writes `agent_inbox_<slug>.json` files (the old buffer protocol); if the retired hook is removed first, nothing reads that buffer any more and messages sit pending until the next manual `mx_agent_inbox` call. Skills-without-proxy update is degraded (delayed delivery), never lost (the buffer still accumulates) — but the order still matters to avoid the degraded window.

Optional: `CLEAN=1` in front of the Phase 2 command (same `SETUP_VERSION` + `SETUP_SHA256`, started with `bash`) clears the `mx*/` skill dirs **that this bundle ships** before re-copying them, so files removed upstream do not linger. Two guarantees: it never touches an `mx*/` dir the bundle does not ship (private, unpublished skills of your own are left alone), and it **moves** rather than deletes — everything lands in `~/.claude/.skills-removed/<timestamp>/`, outside `skills/`, so nothing is loaded as a skill again and nothing is lost if the run was wrong. Delete that dir yourself once the install looks right. Use only if you have NO local unsynced edits in the bundled `mx*`-skills.

Every run also lists files in `hooks/` and `reference/` that the bundle does not ship, without deleting them — those dirs are shared, and a leftover hook stays registered in `settings.json` until Phase 5b removes the entry. Review the list; deletion is your call.

### `--update-rules` (mx-rules marker only — fast path)
- `--update-rules` — Re-runs Phase 2 (which downloads the full skills bundle) and Phase 5c (CLAUDE.md mx-rules marker merge). Skills + hooks get refreshed as collateral; if you want only the marker block updated without skill refresh, edit `~/.claude/CLAUDE.md` manually between the markers.

### `--update-proxy` (proxy binary swap only)
Only re-runs Phase 3: `mx_ping()` → forward per-platform URLs + checksums → `install-proxy.sh` → replace `~/.claude/mxMCPProxy[.exe]` (the script picks Windows/macOS by `uname`). INI left untouched. Use when the server build moved ahead of the local proxy.

⚡ Stop the running proxy first (`taskkill /IM mxMCPProxy.exe /F` on Windows) — staging+mv mitigates file lock but a clean swap is more reliable.

### `--with-superpowers` (optional bridge plugin)

Installs the optional `superpowers` plugin (Claude Code official marketplace). It provides `brainstorming`, `executing-plans`, `subagent-driven-development`, `systematic-debugging` etc. The mx*-skills work **fully without it**; when present they use it for extra rigour.

```bash
claude plugin install superpowers@claude-plugins-official
```

⚡ **Opt-in only** — never installed by the default `/mxSetup`, `--update`, `--update-rules` or `--update-proxy` flows (no forced third-party dependency — gh#2). Marketplace `claude-plugins-official` is built into Claude Code; if absent, run `claude plugin marketplace add` first. Verify after install: `claude plugin list` shows `superpowers`.

### `--with-no-ai-coauthor` (optional attribution guard)

Registers the PreToolUse hook `no-ai-coauthor.js` (shipped in `hooks/` by `install-skills.sh`, inactive until registered). It denies `git commit|tag|notes|rebase|merge|filter-branch`, `gh pr|release|issue` and `svn commit` when the message, inline or via `-F`/`--file`/`--body-file`/`--notes-file`, carries a `Co-Authored-By`/`Signed-off-by` line naming Claude or Anthropic, `noreply@anthropic.com`, or the "Generated with Claude Code" footer. Reason: a rule in memory or CLAUDE.md alone does not stop the harness attribution instruction; a hook does.

Add under `hooks.PreToolUse` to the group with matcher `Bash|PowerShell` (create the group if absent; skip if an entry with this `command` exists, but add a missing `onFailure`):
```json
{"type":"command","command":"node ~/.claude/hooks/no-ai-coauthor.js","timeout":10,"onFailure":"block"}
```
`onFailure: "block"` (Claude Code >= 2.1.295, docs: code.claude.com/docs/en/hooks) makes a crash, timeout or unexpected exit block the command instead of letting it through. Also set top-level `"attribution": {"commit": "", "pr": ""}` if `attribution` is absent (never overwrite an existing value).

⚡ **Precheck before registering:** `node --version` and `test -f ~/.claude/hooks/no-ai-coauthor.js` must both succeed, else abort and register nothing. Reason: with `onFailure: "block"` a missing Node or script fails the hook, and a failing hook on this matcher blocks EVERY Bash/PowerShell call (fail-closed by design; recovery = remove the entry with the Edit tool). Known limits (the hook guards against an accidental trailer, not deliberate evasion): it scans the command text plus every `-F`/`--file`/`--body-file`/`--notes-file` file it can resolve (`~`, `$HOME`, `git -C`, Git-Bash `/c/...`); stdin (`-F -`, `< file`), files written or switched to (`cd`) in the same command and other `$VAR` paths are not read; a command that merely mentions a git verb and the trailer text (e.g. a grep) is denied too — split it.

⚡ **Opt-in only** — never registered by the default `/mxSetup`, `--update`, `--update-rules` or `--update-proxy` flows, and Phase 5b skips its row in `references/hooks-table.md`. `--update` leaves an existing registration alone except one step: if an entry with this `command` exists and lacks `onFailure`, add `"onFailure": "block"` (precheck above first). Requires Node.js. Verify: `echo '{"tool_name":"Bash","tool_input":{"command":"ls"}}' | node ~/.claude/hooks/no-ai-coauthor.js` prints nothing and exits 0.

## Rules

- **!mx_onboard_developer** — Skills come from GitHub, not from the server
- **!Python !jq** — Write/Edit tools for files, Bash only for curl/claude-mcp
- **API key never displayed** — only last 4 characters (`mxk_****15c`)
- **Skills always overwritten** — GitHub = source of truth
- **Encoding:** UTF-8 without BOM
- **MCP scope:** ALWAYS `-s user`
- **Interactive questions** (`?user`) → AskUserQuestion tool (structured options) !freetext
