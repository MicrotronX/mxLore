# mxLoreOrchestrator

Single Windows executable that hosts Claude Code consoles (ConPTY + pwsh) and
shows them as tabs in the browser. The server owns the processes; closing the
browser does not stop them, and reconnecting replays up to 1 MiB of scrollback.

## Requirements (Windows)

- Windows 10 version 1809 or Windows Server 2019, or later (pseudo console API).
- PowerShell: `pwsh.exe` (PowerShell 7) is used when it is on the `PATH`, otherwise
  Windows PowerShell (`powershell.exe`).
- Claude Code installed, with `claude` on the `PATH` of the user who runs the
  orchestrator, or its command set as `claudeCommand` in the config file.

For macOS see [macOS](#macos).

## Build

    bash build.sh        # -> bin/mxLoreOrchestrator.exe (Go 1.23+)

## Run

    mxLoreOrchestrator.exe [--data <dir>] [--listen 127.0.0.1:8443]

Private data (config, certificate, sessions) lives in `%LOCALAPPDATA%\mxLoreOrchestrator`
unless `--data` names another directory; never point it into a repository checkout.

Claude tabs start with `--settings <data>/claude-hooks.json`. It adds a `SessionStart`
and a `SessionEnd` hook through which Claude Code reports the session a tab runs, so a
restart reopens the right one. Your own settings files are not changed. A
`claudeCommand` that brings its own `--settings` gets no hooks; the orchestrator then
takes the newest transcript in the project folder (without `claude -p` sessions).

Sign-in uses an mxLore key (plus a TOTP code once 2FA is on). A self-signed TLS
certificate (`cert.pem`, `key.pem`) is generated in the data directory. Open
https://localhost:8443.

While no mxLore developer is bound (setup mode) the orchestrator writes a setup
code to `<data>/setup-code.txt` (readable only by the current user, new code on
every start). The mxLore server address can be set on the login page with that
code. The first mxLore sign-in also needs the setup code, binds the developer
and must then set up 2FA before anything else works. Once bound, changing the
address before sign-in needs a TOTP code and returns to setup mode.

Flags: `--recovery` (prints a one-time key valid until the process exits),
`--mxlore-url <url>` (http only for this computer, https otherwise),
`--mxlore-unbind`, `--enable-2fa`, `--disable-2fa`, `--listen`, `--data`.

## macOS

- Requirements: Apple Silicon (arm64). The binary is built with
  `CGO_ENABLED=0 GOOS=darwin GOARCH=arm64` (`bash build.sh` writes it to
  `bin/darwin/mxLoreOrchestrator`; `SKIP_DARWIN=1` skips it). Consoles run your
  login shell (`$SHELL`, else `/bin/zsh`) on a pseudo terminal.
- Install: copy the binary from `orchestrator/darwin/` in the release package.
- Data folder: `os.UserConfigDir()/mxLoreOrchestrator`, i.e.
  `~/Library/Application Support/mxLoreOrchestrator`, unless `--data` names
  another directory. Files are created with mode 0600.
- Known limits: the binary is not notarized (the Go linker only adds an ad-hoc
  signature), so Gatekeeper may block a copy that carries the download
  quarantine flag; stopping a console signals the shell's process group and the
  terminal's foreground group, background jobs in other groups keep running;
  Windows-only features (ConPTY, `conpty.dll`, `OpenConsole.exe`) do not apply.

## Security

- HTTPS only, session cookie `HttpOnly; Secure; SameSite=Strict`. Sessions slide on use and are persisted in `sessions.json`. Length = `sessionDays` (default 7, setting 1-90); an mxLore-key session is capped at that length from login.
- Login rate limit: 5 failures per minute per IP.
- Host header must be localhost/127.0.0.1 on the configured port; state-changing
  requests and WebSocket upgrades must carry a matching `Origin`.
