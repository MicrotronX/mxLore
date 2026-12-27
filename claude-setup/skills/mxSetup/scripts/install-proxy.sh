#!/usr/bin/env bash
# Download mxMCPProxy and verify integrity, then install to ~/.claude.
# Cross-platform: selects the right binary by `uname` (Windows .exe /
# macOS arm64 / macOS Intel). Candidate URLs are passed in as env vars by the
# caller (mxSetup, resolved from mx_ping) — this script hardcodes NO
# project-specific URL.
set -euo pipefail

CLAUDE_HOME="${CLAUDE_HOME:-$HOME/.claude}"
MIN_SIZE="${MIN_SIZE:-102400}"  # 100 KB

# --- Platform detection (deterministic, not caller-supplied) ----------------
UNAME_S="$(uname -s 2>/dev/null || echo unknown)"
UNAME_M="$(uname -m 2>/dev/null || echo unknown)"
case "$UNAME_S" in
  Darwin)                         PLATFORM="darwin"  ;;
  MINGW*|MSYS*|CYGWIN*|Windows_NT) PLATFORM="windows" ;;
  *)                              PLATFORM="$UNAME_S" ;;
esac

# --- Resolve URL + destination per platform ---------------------------------
# Windows: PROXY_URL + EXPECTED_SHA256 (mx_ping proxy_sha256).
# macOS:   PROXY_URL_DARWIN_<ARCH> + EXPECTED_SHA256_DARWIN_<ARCH>
#          (mx_ping proxy_sha256_darwin_<arch>).
# No checksum -> exit 4, nothing downloaded. ALLOW_UNVERIFIED=1 installs anyway;
# only after the developer agreed.
RESOLVED_URL=""
DEFAULT_DEST=""
WANT_SHA=""
CHMOD_X=0     # set the executable bit (POSIX targets)

case "$PLATFORM" in
  windows)
    : "${PROXY_URL:?PROXY_URL must be set (resolved from mx_ping proxy_download_url)}"
    RESOLVED_URL="$PROXY_URL"
    WANT_SHA="${EXPECTED_SHA256:-}"
    DEFAULT_DEST="$CLAUDE_HOME/mxMCPProxy.exe"
    ;;
  darwin)
    case "$UNAME_M" in
      arm64|aarch64)
        : "${PROXY_URL_DARWIN_ARM64:?PROXY_URL_DARWIN_ARM64 must be set (mx_ping proxy_download_url_darwin_arm64)}"
        RESOLVED_URL="$PROXY_URL_DARWIN_ARM64"
        WANT_SHA="${EXPECTED_SHA256_DARWIN_ARM64:-}"
        ;;
      x86_64|amd64)
        : "${PROXY_URL_DARWIN_AMD64:?PROXY_URL_DARWIN_AMD64 must be set (mx_ping proxy_download_url_darwin_amd64)}"
        RESOLVED_URL="$PROXY_URL_DARWIN_AMD64"
        WANT_SHA="${EXPECTED_SHA256_DARWIN_AMD64:-}"
        ;;
      *)
        echo "ERROR: unsupported macOS arch '$UNAME_M' (expected arm64 or x86_64)." >&2
        exit 1
        ;;
    esac
    DEFAULT_DEST="$CLAUDE_HOME/mxMCPProxy"
    CHMOD_X=1
    ;;
  *)
    echo "ERROR: unsupported platform '$UNAME_S'. mxMCPProxy ships for Windows + macOS only." >&2
    exit 1
    ;;
esac

DEST="${DEST:-$DEFAULT_DEST}"
DEST_NEW="${DEST}.new"

# --- Checksum available? (before any download) ------------------------------
WANT_SHA="$(printf '%s' "$WANT_SHA" | tr 'A-F' 'a-f')"
if [ -n "$WANT_SHA" ]; then
  if ! [[ "$WANT_SHA" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: the expected checksum is not a SHA-256 (64 hex digits). Nothing installed." >&2
    exit 2
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    sha_of() { sha256sum < "$1" | awk '{print $1}'; }
  elif command -v shasum >/dev/null 2>&1; then
    sha_of() { shasum -a 256 < "$1" | awk '{print $1}'; }
  else
    echo "ERROR: neither sha256sum nor shasum found, cannot verify the download. Nothing installed." >&2
    exit 2
  fi
elif [ "${ALLOW_UNVERIFIED:-0}" != "1" ]; then
  echo "STOP: no checksum for the proxy. Nothing downloaded, an installed proxy stays as it is." >&2
  echo "  If the skills were updated in this same run: run /mxSetup --update once more." >&2
  echo "  Otherwise the mxLore server sent no checksum. Ask the developer first; only if" >&2
  echo "  they agree, run again with ALLOW_UNVERIFIED=1." >&2
  exit 4
fi

# --- Running-process warning (best-effort, OS-aware, non-fatal) -------------
if [ "$PLATFORM" = "windows" ]; then
  if command -v ps >/dev/null 2>&1 && ps -W 2>/dev/null | grep -i -q mxMCPProxy; then
    echo "WARN: mxMCPProxy.exe appears to be running — consider 'taskkill /IM mxMCPProxy.exe /F' before update." >&2
  fi
else
  if command -v pgrep >/dev/null 2>&1 && pgrep -f mxMCPProxy >/dev/null 2>&1; then
    echo "WARN: mxMCPProxy appears to be running — quit Claude Code / kill it before update if the swap fails." >&2
  fi
fi

mkdir -p "$CLAUDE_HOME"
echo "Platform: $PLATFORM/$UNAME_M  ->  $DEST"

# --- Staged download (write to .new, swap on success) -----------------------
# HTTPS proto-pin blocks any accidental http:// fallback or redirect. Plain
# http:// is accepted only for the localhost admin_port (server without an
# external admin URL); redirects stay https-only.
case "$RESOLVED_URL" in
  *@*) PROTO='=https' ;;
  http://localhost:[0-9]*/*|http://127.0.0.1:[0-9]*/*) PROTO='=http,https' ;;
  *) PROTO='=https' ;;
esac
curl -fL --proto "$PROTO" --proto-redir '=https' --retry 3 --max-time 300 --connect-timeout 10 -o "$DEST_NEW" "$RESOLVED_URL" \
  || { rm -f "$DEST_NEW"; echo "ERROR: proxy download failed from $RESOLVED_URL" >&2; exit 1; }

# --- Integrity check --------------------------------------------------------
SIZE=$(wc -c < "$DEST_NEW")
if [ -n "$WANT_SHA" ]; then
  ACTUAL_SHA256="$(sha_of "$DEST_NEW")"
  if [ "$ACTUAL_SHA256" != "$WANT_SHA" ]; then
    rm -f "$DEST_NEW"
    echo "ERROR: SHA256 mismatch (expected $WANT_SHA, got $ACTUAL_SHA256). Nothing installed." >&2
    exit 3
  fi
  echo "SHA256 verified: $ACTUAL_SHA256"
else
  echo "WARN: NOT VERIFIED (no checksum, ALLOW_UNVERIFIED=1), size check only" >&2
  if [ "$SIZE" -lt "$MIN_SIZE" ]; then
    echo "ERROR: $DEST_NEW is $SIZE bytes (<$MIN_SIZE). Download failed." >&2
    rm -f "$DEST_NEW"
    exit 1
  fi
fi

# --- Install (atomic-ish swap) ----------------------------------------------
mv -f "$DEST_NEW" "$DEST" \
  || { echo "ERROR: mv $DEST_NEW -> $DEST failed (file locked? proxy still running?)" >&2; rm -f "$DEST_NEW"; exit 1; }

if [ "$CHMOD_X" -eq 1 ]; then
  chmod +x "$DEST"
fi

echo "Done. Proxy installed at $DEST ($SIZE bytes)."
