#!/usr/bin/env bash
# Install/update mxLoreOrchestrator into ~/.claude (Windows, or macOS on Apple Silicon).
# Caller (mxSetup) passes ORCH_URL + ORCH_SHA256 from mx_ping; nothing is hardcoded.
#   Windows: orchestrator_download_url / orchestrator_sha256 (+ ORCH_FILES).
#   macOS:   orchestrator_download_url_darwin_arm64 / orchestrator_sha256_darwin_arm64
#            (no ORCH_FILES). Installs ~/.claude/mxLoreOrchestrator, builds
#            ~/Applications/mxLore Orchestrator.app and a Desktop link to it.
# Optional ORCH_FILES = "name=sha256 name=sha256 ..." from mx_ping
# orchestrator_files: extra files next to the exe (conpty.dll, OpenConsole.exe,
# THIRD-PARTY-NOTICES.txt), downloaded from "$ORCH_URL/<name>". Without
# conpty.dll + OpenConsole.exe the orchestrator falls back to the Windows ConPTY.
# MODE=install (default) | update (only if exe exists AND a sha differs).
# Never kills a running orchestrator: a locked file is renamed to .old
# (allowed on Windows), the new one takes its place, restart is up to the user.
# Exit: 0 installed/updated, 2 skipped (unsupported platform / up to date / not installed), 1 error.
set -euo pipefail

CLAUDE_HOME="${CLAUDE_HOME:-$HOME/.claude}"
MODE="${MODE:-install}"

case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*) PLATFORM=windows; EXE_NAME="mxLoreOrchestrator.exe" ;;
  Darwin)
    # Under Rosetta uname -m reports x86_64 on Apple Silicon; the hardware flag does not.
    case "$(uname -m 2>/dev/null)/$(sysctl -n hw.optional.arm64 2>/dev/null)" in
      arm64/*|aarch64/*|*/1) ;;
      *) echo "mxLoreOrchestrator for macOS supports Apple Silicon (arm64) only - this Mac is not supported."; exit 2 ;;
    esac
    PLATFORM=darwin; EXE_NAME="mxLoreOrchestrator"; ORCH_FILES="" ;;
  *) exit 2 ;;
esac
DEST="$CLAUDE_HOME/$EXE_NAME"
: "${ORCH_URL:?ORCH_URL must be set (mx_ping orchestrator download url for this platform)}"
: "${ORCH_SHA256:?ORCH_SHA256 must be set (mx_ping orchestrator sha256 for this platform)}"
if command -v sha256sum >/dev/null 2>&1; then
  sha_of() { sha256sum "$1" | awk '{print $1}'; }
elif command -v shasum >/dev/null 2>&1; then
  sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  echo "ERROR: neither sha256sum nor shasum found" >&2; exit 1
fi

# macOS: app bundle so a double-click starts the orchestrator without a Terminal
# window, plus a Desktop link to it. Idempotent; the bundle only launches the
# binary in ~/.claude, so binary updates need no rebuild. Failures here only warn:
# the binary itself is installed either way.
make_app() {
  local app="$HOME/Applications/mxLore Orchestrator.app"
  local link="$HOME/Desktop/mxLore Orchestrator.app"
  mkdir -p "$app/Contents/MacOS" "$HOME/Library/Logs" || { echo "WARN: cannot create $app" >&2; return 0; }
  cat > "$app/Contents/Info.plist" <<'PLIST' || { echo "WARN: cannot write the app bundle." >&2; return 0; }
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>mxLoreOrchestrator</string>
  <key>CFBundleIdentifier</key><string>dev.mxlore.orchestrator</string>
  <key>CFBundleName</key><string>mxLore Orchestrator</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
</dict>
</plist>
PLIST
  cat > "$app/Contents/MacOS/mxLoreOrchestrator" <<'LAUNCH' || { echo "WARN: cannot write the app launcher." >&2; return 0; }
#!/bin/sh
exec "$HOME/.claude/mxLoreOrchestrator" >>"$HOME/Library/Logs/mxLoreOrchestrator.log" 2>&1
LAUNCH
  chmod 755 "$app/Contents/MacOS/mxLoreOrchestrator" || { echo "WARN: cannot make the app launcher executable." >&2; return 0; }
  # Ad-hoc signature over the assembled bundle; failure only costs the signature.
  if command -v codesign >/dev/null 2>&1; then
    codesign --force --sign - "$app" >/dev/null 2>&1 || echo "WARN: ad-hoc signing of $app failed." >&2
  fi
  local linked=""
  if [ -d "$HOME/Desktop" ]; then
    if [ -e "$link" ] && [ ! -L "$link" ]; then
      echo "WARN: $link exists and is not a link - left as is." >&2
    elif ln -sfn "$app" "$link" 2>/dev/null; then
      linked=" + Desktop link"
    else
      echo "WARN: could not create the Desktop link $link." >&2
    fi
  fi
  echo "App: $app$linked. Log: ~/Library/Logs/mxLoreOrchestrator.log"
}

if [ "$MODE" = "update" ]; then
  [ -f "$DEST" ] || { echo "Orchestrator not installed locally - skip."; exit 2; }
fi

# https only, except the localhost admin_port (server without an external admin URL).
case "$ORCH_URL" in
  *@*) PROTO='=https' ;;
  http://localhost:[0-9]*/*|http://127.0.0.1:[0-9]*/*) PROTO='=http,https' ;;
  *) PROTO='=https' ;;
esac

# Work list: "name sha url"
ITEMS="$EXE_NAME $ORCH_SHA256 $ORCH_URL"
for pair in ${ORCH_FILES:-}; do
  name="${pair%%=*}"; sha="${pair#*=}"
  case "$name" in
    ''|*/*|*\\*|*..*) echo "ERROR: invalid file name in ORCH_FILES: $name" >&2; exit 1 ;;
  esac
  ITEMS="$ITEMS
$name $sha ${ORCH_URL%/}/$name"
done

# Pending = missing or different hash. Leftover .old removed if no longer locked.
PENDING=""
while read -r name sha url; do
  d="$CLAUDE_HOME/$name"
  rm -f "$d.old" 2>/dev/null || true
  if [ -f "$d" ] && [ "$(sha_of "$d")" = "$sha" ]; then continue; fi
  # Still locked: the file from the last swap is in use, a second swap cannot rename over it.
  if [ -f "$d.old" ]; then
    echo "The previous update is still pending - restart the orchestrator, then run the update again."; exit 2
  fi
  PENDING="$PENDING
$name $sha $url"
done <<< "$ITEMS"
PENDING="${PENDING#
}"
if [ -z "$PENDING" ]; then
  # Binary current: still repair a missing app bundle / Desktop link on install.
  if [ "$PLATFORM" = darwin ] && [ "$MODE" = install ]; then make_app; fi
  echo "Orchestrator up to date."; exit 2
fi

mkdir -p "$CLAUDE_HOME"
cleanup_new() { while read -r n _ _; do rm -f "$CLAUDE_HOME/$n.new"; done <<< "$PENDING"; }

# Download + verify everything first; swap only when all files are good.
while read -r name sha url; do
  d="$CLAUDE_HOME/$name"
  curl -fL --proto "$PROTO" --proto-redir '=https' --retry 3 --max-time 300 --connect-timeout 10 \
    -o "$d.new" "$url" \
    || { cleanup_new; echo "ERROR: download failed from $url" >&2; exit 1; }
  actual="$(sha_of "$d.new")"
  if [ "$actual" != "$sha" ]; then
    cleanup_new
    echo "ERROR: $name SHA256 mismatch (expected $sha, got $actual). Step aborted." >&2
    exit 1
  fi
done <<< "$PENDING"

LOCKED=0
while read -r name sha _; do
  d="$CLAUDE_HOME/$name"
  if [ -f "$d" ]; then
    mv -f "$d" "$d.old" \
      || { cleanup_new; echo "ERROR: cannot rename $d to .old" >&2; exit 1; }
  fi
  if [ "$PLATFORM" = darwin ]; then chmod 755 "$d.new"; fi
  mv -f "$d.new" "$d" \
    || { [ -f "$d.old" ] && mv -f "$d.old" "$d"; cleanup_new; echo "ERROR: cannot move $d.new into place" >&2; exit 1; }
  echo "Installed $d (sha256 $sha)."
  # .old stays only while the previous file is still in use.
  rm -f "$d.old" 2>/dev/null || true
  if [ -f "$d.old" ]; then LOCKED=1; fi
done <<< "$PENDING"

if [ "$LOCKED" = 1 ]; then
  echo "The running orchestrator keeps the old files - restart it to use the new ones."
fi

# Update only swaps the binary: the bundle and a Desktop link the user removed stay as they are.
if [ "$PLATFORM" = darwin ] && [ "$MODE" = install ]; then make_app; fi
exit 0
