# Installation Guide

Detailed instructions for setting up mxLore on a fresh Windows system.

> **Quick version:** See [Install the Server](../README.md#install-the-server) in README.md.

## Prerequisites

- **Windows x64** (Server 2019+, Windows 10/11)
- **MariaDB 10.6+** (recommended: 11.x for semantic search with VECTOR support)
- **Claude Code CLI**, claude.ai, Cursor, or any MCP-compatible client
- **[Node.js](https://nodejs.org/)** — required by 7 of the 9 hooks. Without Node.js the server and all 46 MCP tools work
  normally, but session state tracking, the Recall-Gate, and the Orchestrator stay
  inactive — silently. Install it before running `/mxSetup`.

## Step 1: Install MariaDB

Download the Windows MSI installer from [mariadb.org/download](https://mariadb.org/download/):
- Choose **"MariaDB Server"** for Windows x86_64
- Pick the latest 11.x stable release

During installation:
1. Set a **root password** and write it down — you'll need it in step 3
2. Keep the default port **3306** and service name
3. Check **"Enable access from remote machines"** only if mxLore will run on a different machine
4. Leave everything else at defaults

> **Required — add MariaDB `bin\` to the system PATH.** mxLore loads the MariaDB
> client library `libmariadb.dll` from your installation. On a fresh server that
> DLL fails to load unless its OpenSSL dependencies (which live in MariaDB's
> `bin\` folder, **not** in `lib\`) can be resolved — otherwise the server aborts
> on boot with `FireDAC ... -314 ... The specified module could not be found`.
> Add e.g. `C:\Program Files\MariaDB 12.3\bin` to the **system** PATH
> (System Properties → Environment Variables → System variables → Path), then
> restart the machine or the server process. See
> [Troubleshooting](troubleshooting.md#server-wont-start) if the error persists.

You do not need to create a database: the server creates it on the first start.

### Recommended: a separate database user

The server works with `root`, but logs a warning. A user with rights on this one database is safer. Open `mysql -u root -p` and run:

```sql
CREATE USER 'mxlore'@'localhost' IDENTIFIED BY 'your_password';
GRANT ALL ON mxai_knowledge.* TO 'mxlore'@'localhost';
```

Then set `Username=mxlore` and this password in Step 3.

## Step 2: Extract mxLore

Download the latest release ZIP from [GitHub Releases](https://github.com/MicrotronX/mxLore/releases) and extract it to a directory of your choice, e.g. `C:\mxLore\`.

You should see:

```
mxLoreMCP.exe          — Server (console mode)
mxLoreMCPGui.exe       — Server (GUI with tray icon)
mxLoreMCP.ini.example  — Configuration template
sql/setup.sql          — Database schema
admin/www/             — Admin UI files
claude-setup/          — Skills, hooks, proxy for Claude Code
```

## Step 3: Configure

```bash
copy mxLoreMCP.ini.example mxLoreMCP.ini
```

Open `mxLoreMCP.ini` in a text editor and set the password of the database user:

```ini
[Database]
Password=your_password
```

**That's the only required change.** All other defaults work out of the box:
- `Host=localhost` / `Port=3306` — standard MariaDB
- `Database=mxai_knowledge` — created on the first start
- `BindAddress=127.0.0.1` — secure localhost-only access
- MariaDB client library (`libmariadb.dll`) is auto-detected from your installation

### Optional: Team / LAN access

If other machines need to connect to mxLore:

```ini
[Server]
BindAddress=0.0.0.0

[Admin]
AdminBindAddress=127.0.0.1   ; keep local; set 0.0.0.0 only if the Admin UI must be reachable over LAN
```

LAN access needs the `http://+:8080/` reservation (see Step 4).

`AdminBindAddress` controls the Admin UI (port 8081) and is honoured: default `127.0.0.1`, blank means `127.0.0.1`, `0.0.0.0` means all interfaces.

`BindAddress` (MCP, port 8080) works the same way.

A specific address (e.g. `127.0.0.1`) needs a URL reservation for exactly that address, and no `http://+:port/` reservation may exist for the same port. While a `+` reservation exists, Windows answers every request with 503:

```
netsh http delete urlacl url=http://+:8080/
netsh http delete urlacl url=http://+:8081/
netsh http add urlacl url=http://127.0.0.1:8080/ sddl=D:(A;;GX;;;WD)
netsh http add urlacl url=http://127.0.0.1:8081/ sddl=D:(A;;GX;;;WD)
```

For `0.0.0.0` (all interfaces) use the `http://+:<port>/` reservation from Step 4 and delete any specific-address reservation on the same port first (`netsh http delete urlacl url=http://127.0.0.1:8080/`, same for 8081).

The server logs the required command at startup when a listener is bound to a specific address.

Upgrading from a build before this setting: both listeners now honour their bind address, and the Admin UI defaults to localhost only. If only the old `http://+:port/` reservation exists, the server detects this at startup, falls back to listening on all interfaces (as before the update) and logs an ERROR with the commands to fix it. Switch the reservations as shown above and restart to get the localhost-only binding.

See [Network Security](../README.md#network-security) for HTTPS requirements.

## Step 4: Register URL (one-time, as Administrator)

Windows requires URL reservations for HTTP servers. The reservation must match the bind address in the INI. Open a **Command Prompt as Administrator** and run the block that fits your setup.

Default (`BindAddress=127.0.0.1`, `AdminBindAddress=127.0.0.1`, localhost only):

```bash
netsh http add urlacl url=http://127.0.0.1:8080/ sddl=D:(A;;GX;;;WD)
netsh http add urlacl url=http://127.0.0.1:8081/ sddl=D:(A;;GX;;;WD)
```

All interfaces (`0.0.0.0`; a blank value means `127.0.0.1`):

```bash
netsh http add urlacl url=http://+:8080/ sddl=D:(A;;GX;;;WD)
netsh http add urlacl url=http://+:8081/ sddl=D:(A;;GX;;;WD)
```

| INI value | Reservation | Reachable from |
|-----------|-------------|----------------|
| `127.0.0.1` (default) or blank | `http://127.0.0.1:<port>/` | this machine only |
| a LAN IP, e.g. `192.168.1.5` | `http://192.168.1.5:<port>/` | that interface only |
| `0.0.0.0` | `http://+:<port>/` | all interfaces |

Never keep a `+` reservation and a specific-address reservation on the same port: the `+` one wins and every request answers 503. Check with `netsh http show urlacl`, remove a wrong one with `netsh http delete urlacl url=<url>`.

You only need to do this once. After that, the server runs without admin rights.

> **Note:** If you change the ports in the INI, adjust the URLs accordingly.

## Step 5: First Start

```bash
mxLoreMCP.exe
```

In PowerShell type `.\mxLoreMCP.exe`. Or double-click `mxLoreMCPGui.exe` for the GUI version with tray icon.

The server will:
1. Auto-detect your MariaDB installation (checks registry, `C:\Program Files\MariaDB*`, common paths)
2. Create the database and all tables automatically on first boot (using `sql/setup.sql`)
3. XOR-obfuscate the plain text password in the INI (auto-encrypt)
4. Start the **MCP server** on port 8080
5. Start the **Admin UI** on port 8081
6. Log everything to `logs/mxLoreMCP.log`

### What to expect

The console prints one JSON line per message. On the first start, look for these:

```
Database "mxai_knowledge" created
Auto-schema: setup.sql imported successfully via mysql CLI
MCP server started on port 8080
Admin server started on port 8081
```

If you see errors, check [Troubleshooting](troubleshooting.md).

### Stopping the server

Press `Ctrl+C` in the console window, or exit the GUI from the tray icon. After a Self-Update the console server runs without a visible window. To stop it then, end `mxLoreMCP.exe` in the Task Manager or run `taskkill /F /IM mxLoreMCP.exe`, and start it again as usual if you want the window back.

### Optional: Start automatically after a reboot

mxLore does not install itself as a Windows service. A Scheduled Task can start it at system startup, without a logged-in user. Use a small script that also starts the server again when it ends, because after a Self-Update a server without a desktop only exits and waits to be restarted.

1. Create `start-mxlore.cmd` in the mxLore folder:

   ```bat
   @echo off
   cd /d "%~dp0"
   :loop
   mxLoreMCP.exe
   ping -n 6 127.0.0.1 >nul
   goto loop
   ```

2. Register it once in PowerShell **as Administrator** (adjust the path):

   ```powershell
   $action   = New-ScheduledTaskAction -Execute 'C:\mxLore\start-mxlore.cmd'
   $trigger  = New-ScheduledTaskTrigger -AtStartup
   $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
   Register-ScheduledTask -TaskName 'mxLore Server' -Action $action -Trigger $trigger -Settings $settings -User 'SYSTEM' -RunLevel Highest
   Start-ScheduledTask -TaskName 'mxLore Server'
   ```

   `-ExecutionTimeLimit` matters: by default Windows stops a task after 72 hours.

To stop the server: `Stop-ScheduledTask -TaskName 'mxLore Server'`. Logs still go to `logs\mxLoreMCP.log`.

> **Already using the task from an older version of this guide?** It has the 72-hour limit and does not start the server again after a Self-Update. Remove it with `Unregister-ScheduledTask -TaskName 'mxLore Server'` and register it again as shown above.

Prefer the GUI EXE instead? Put a shortcut to `mxLoreMCPGui.exe` into `shell:startup` of the account that stays logged in.

## Step 6: Verify

Open `http://localhost:8081` in your browser. You should see the Admin UI.

**API test** from command line:

```bash
curl http://localhost:8080/mcp -X POST -H "Content-Type: application/json" -d "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"test\",\"version\":\"1\"}},\"id\":1}"
```

Expected: JSON response containing `"name":"mxLore"` and `"version":"2.4.0"`.

## Step 7: Create First Team Member

The Admin UI is open without login on first start (no team members exist yet).

1. Click **"New member"** in the Team Members page
2. Enter a name, optional email, and role
3. After creation, you'll be taken to **Connect Team** with an invite dialog
4. Generate an invite link or create an API key manually

**Copy your API key** — you'll need it to connect AI clients.

## Step 8: Connect Your AI Client

See [Team Onboarding](team-onboarding.md) for detailed instructions for each client:
- Claude Code (`/mxSetup`)
- claude.ai (Settings > Integrations)
- Cursor / Windsurf (JSON config)
- Other MCP clients (Bearer header)

## Password Security

The INI file supports two password formats:

| Format | Example | Notes |
|--------|---------|-------|
| **Plain text** | `Password=mypassword` | Simplest. Auto-encrypted on first boot. |
| **XOR obfuscated** | `PasswordEnc=A1B2C3...` | Generate with `mxLoreMCP.exe --encrypt "mypassword"` |

> **Note:** XOR obfuscation prevents casual reading of passwords. It is NOT encryption. For real security, restrict file system access to `mxLoreMCP.ini`.

## Directory Structure (after first boot)

```
mxLoreMCP.exe           — Server (console)
mxLoreMCPGui.exe        — Server (GUI with tray icon)
mxMCPProxy.exe          — MCP proxy for Claude Code integration
mxLoreMCP.ini           — Your configuration
mxLoreMCP.ini.example   — Config template (reference)
sql/
  setup.sql             — Database schema (auto-run on first boot)
  043-embedding-vector.sql — Semantic search (MariaDB 11.6+, optional)
  044-tool-call-log.sql — MCP call metrics (auto-run)
admin/
  www/                  — Admin UI (HTML/CSS/JS, served by the server)
lib/
  libmariadb.dll        — MariaDB client (auto-detected or manually placed)
logs/                   — Auto-created, log rotation at 5 MB
backups/                — Auto-created, mysqldump backups
claude-setup/           — Skills, hooks, proxy, reference docs for Claude Code
```
