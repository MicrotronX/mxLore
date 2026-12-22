#!/usr/bin/env bash
# Build mxLoreOrchestrator (Windows, ConPTY). Output: bin/mxLoreOrchestrator.exe
set -euo pipefail
cd "$(dirname "$0")"
# Repo lives under both git and svn; disable VCS stamping.
export GOFLAGS="-buildvcs=false"
# Optional $1 = output path (release builds use their own, the running bin/ EXE is locked).
OUT="${1:-bin/mxLoreOrchestrator.exe}"
mkdir -p "$(dirname "$OUT")"
echo "Building mxLoreOrchestrator (windows/$(go env GOARCH))..."
GOOS=windows go build -trimpath -ldflags "-s -w" -o "$OUT" .
echo "Done: $OUT"

# macOS (Apple Silicon): pure-Go cross-compile, no cgo. Opt out with
# SKIP_DARWIN=1. Output sits in a darwin/ folder next to the Windows EXE and
# carries no conpty.dll / OpenConsole.exe (those are Windows-only).
if [ -z "${SKIP_DARWIN:-}" ]; then
  DARWIN_OUT="$(dirname "$OUT")/darwin/mxLoreOrchestrator"
  mkdir -p "$(dirname "$DARWIN_OUT")"
  # A failed build must not leave the previous binary behind (release would ship it).
  rm -f "$DARWIN_OUT"
  echo "Building mxLoreOrchestrator (darwin/arm64)..."
  # Non-fatal so a darwin-only failure never blocks the Windows served-copy refresh below.
  if CGO_ENABLED=0 GOOS=darwin GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o "$DARWIN_OUT" .; then
    echo "Done: $DARWIN_OUT"
    DARWIN_OK=1
  else
    echo "WARN: darwin build failed" >&2
  fi
fi

# Dev/base machine: the local server delivers <server-dir>/orchestrator/ to
# /mxSetup clients. Refresh it on every build so it never goes stale, and ship
# the Microsoft ConPTY next to the EXE (without it Windows' ConPTY is used).
SERVE_DIR="../../orchestrator"
if [ -f "../../mxLoreMCP.exe" ] && [ -f bin/conpty.dll ] && [ -f bin/OpenConsole.exe ]; then
  mkdir -p "$SERVE_DIR"
  cp "$OUT" bin/conpty.dll bin/OpenConsole.exe THIRD-PARTY-NOTICES.txt "$SERVE_DIR/"
  echo "Served copy refreshed: $SERVE_DIR (exe + conpty.dll + OpenConsole.exe + notices)"
  # macOS build, only when it was built in this run (never serve a stale binary).
  if [ -n "${DARWIN_OK:-}" ]; then
    mkdir -p "$SERVE_DIR/darwin"
    cp "$DARWIN_OUT" THIRD-PARTY-NOTICES.txt "$SERVE_DIR/darwin/"
    echo "Served copy refreshed: $SERVE_DIR/darwin (mxLoreOrchestrator + notices)"
  else
    # Not built in this run: stop serving (and advertising) an older binary.
    rm -f "$SERVE_DIR/darwin/mxLoreOrchestrator"
  fi
fi
