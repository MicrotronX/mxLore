#!/usr/bin/env bash
# Download mxLore-skills from GitHub and install skills/hooks/reference into ~/.claude/.
#
# NOTE: This script copies hook FILES into $CLAUDE_HOME/hooks/ but does NOT
# modify $CLAUDE_HOME/settings.json — hook REGISTRATION (PreToolUse/PostToolUse/
# Stop/etc. entries) is done by Claude Code in Phase 5b of /mxSetup. Running
# this script standalone leaves hook files on disk but inactive until
# settings.json is updated separately.
set -euo pipefail

# Self-relocation guard. This script lives INSIDE the tree it installs
# (skills/mxSetup/scripts/), so the `cp -r` below overwrites the very file bash
# is still reading line by line; bash then continues at a byte offset of the
# NEW file and dies with nonsense ("]: command not found", "_name: unbound
# variable") before setup-version.json is stamped (observed live on macOS,
# bundle 1.2.40 -> 1.2.41). Run from a private copy instead; the copy is
# removed by the copy itself on exit.
if [ -z "${MXLORE_INSTALL_RELOCATED:-}" ]; then
  _self_copy="$(mktemp "${TMPDIR:-/tmp}/install-skills.XXXXXX")"
  cp "${BASH_SOURCE[0]}" "$_self_copy"
  chmod +x "$_self_copy"
  MXLORE_INSTALL_RELOCATED=1 MXLORE_INSTALL_SELF_COPY="$_self_copy" \
    exec bash "$_self_copy" "$@"
fi
# (the EXIT trap below removes the copy together with the download tmp files)

# What gets installed is decided by the mxLore server, not by GitHub:
#   SETUP_VERSION + SETUP_SHA256  from mx_ping (setup_version, setup_sha256).
#     Downloads the release file of exactly that version and compares its SHA-256.
#   ALLOW_UNVERIFIED=1            installs without a checksum. Only after the
#     developer agreed; /mxSetup asks when this script exits with code 4.
# Overrides (they need SETUP_SHA256 or ALLOW_UNVERIFIED=1 as well):
#   REPO_REF=<branch|tag>  REPO_URL=<https url of a zip>
# Exit codes: 2 = bad input or bundle, 3 = checksum/zip rejected, 4 = no checksum.
REPO_WEB="https://github.com/MicrotronX/mxLore-skills"
REPO_BASE="$REPO_WEB/archive"
CLAUDE_HOME="${CLAUDE_HOME:-$HOME/.claude}"
CLAUDE_MD_STAGE="${CLAUDE_MD_STAGE:-$CLAUDE_HOME/mxLore-skills-CLAUDE.md}"
SETUP_VERSION="${SETUP_VERSION:-}"
SETUP_SHA256="$(printf '%s' "${SETUP_SHA256:-}" | tr 'A-F' 'a-f')"

# The relocated copy is removed on every exit, also on the early ones below.
trap 'rm -f "${MXLORE_INSTALL_SELF_COPY:-}"' EXIT

if [ -n "$SETUP_SHA256" ]; then
  if ! [[ "$SETUP_SHA256" =~ ^[0-9a-f]{64}$ ]]; then
    echo "ERROR: SETUP_SHA256 is not a SHA-256 (64 hex digits). Nothing installed." >&2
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
  echo "STOP: no checksum for the skill package. Nothing installed." >&2
  echo "  The mxLore server sent no setup_sha256 (older server, or SetupSha256 not set in its INI)." >&2
  echo "  Ask the developer first; only if they agree, run again with ALLOW_UNVERIFIED=1." >&2
  exit 4
fi

# Per-run unique TMP paths avoid parallel-invocation races (two /mxSetup --update
# in flight would otherwise trample each other's /tmp/mxLore-skills dir).
# Prefer mktemp (available on Git-Bash + Linux + macOS), fall back to PID suffix.
if command -v mktemp >/dev/null 2>&1; then
  TMP_DIR="$(mktemp -d -t mxLore-skills.XXXXXX)"
  TMP_ZIP="$(mktemp -t mxLore-skills.zip.XXXXXX)"
else
  TMP_DIR="/tmp/mxLore-skills.$$"
  TMP_ZIP="/tmp/mxLore-skills.$$.zip"
  mkdir -p "$TMP_DIR"
fi

# Cleanup /tmp detritus on any exit path (success, error, interrupt).
# TMP_DIR/TMP_ZIP are per-run unique, so the rm is race-free.
trap 'rm -rf "$TMP_DIR" "$TMP_ZIP" 2>/dev/null || true; rm -f "${MXLORE_INSTALL_SELF_COPY:-}"' EXIT

# HTTPS proto-pin (--proto =https --proto-redir =https) blocks any accidental
# http:// fallback or redirect — GitHub archive URLs are always HTTPS, so a
# non-HTTPS hop indicates MITM or misconfiguration and MUST abort.
# Source: REPO_URL as-is > REPO_REF (branch, then tag) > release of SETUP_VERSION
# when there is a checksum for it > main (unverified, agreed by the developer).
_curl_zip() { curl -fL --proto '=https' --proto-redir '=https' --retry 3 --max-time 120 --connect-timeout 10 -o "$TMP_ZIP" "$1"; }
EXPECT_VERSION=""
if [ -n "${REPO_URL:-}" ]; then
  _curl_zip "$REPO_URL"
elif [ -z "${REPO_REF:-}" ] && [ -n "$SETUP_SHA256" ]; then
  if ! [[ "$SETUP_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
    echo "ERROR: SETUP_SHA256 needs a valid SETUP_VERSION (got '$SETUP_VERSION'). Nothing installed." >&2
    exit 2
  fi
  EXPECT_VERSION="$SETUP_VERSION"
  REPO_URL="$REPO_WEB/releases/download/setup-$SETUP_VERSION/mxLore-skills.zip"
  _curl_zip "$REPO_URL" || {
    echo "ERROR: download failed: $REPO_URL. Nothing installed." >&2
    exit 1
  }
else
  REPO_REF="${REPO_REF:-main}"
  REPO_URL="$REPO_BASE/refs/heads/${REPO_REF}.zip"
  _curl_zip "$REPO_URL" || { REPO_URL="$REPO_BASE/refs/tags/${REPO_REF}.zip"; _curl_zip "$REPO_URL"; }
fi

# Checksum first: nothing reads the zip before it matches.
if [ -n "$SETUP_SHA256" ]; then
  _actual="$(sha_of "$TMP_ZIP")"
  if [ "$_actual" != "$SETUP_SHA256" ]; then
    echo "ERROR: SHA-256 mismatch for $REPO_URL" >&2
    echo "  expected $SETUP_SHA256" >&2
    echo "  got      $_actual" >&2
    echo "  The file is not the one the mxLore server approved. Nothing installed." >&2
    exit 3
  fi
  VERIFIED="verified (SHA-256 $_actual)"
  unset _actual
else
  VERIFIED="NOT VERIFIED (no checksum, ALLOW_UNVERIFIED=1)"
fi

# Look at the entry names before unpacking: absolute paths, drive letters,
# backslashes and ".." could write outside TMP_DIR. The bundle never has them.
_entries="$(unzip -Z1 "$TMP_ZIP")" || { echo "ERROR: cannot read the zip. Nothing installed." >&2; exit 3; }
if grep -E -q '^/|^[A-Za-z]:|\\|(^|/)\.\.(/|$)' <<< "$_entries"; then
  echo "ERROR: zip contains unsafe paths. Nothing installed." >&2
  exit 3
fi
# Long listing: a symlink entry starts with "l" in the mode column
_entries="$(unzip -Z "$TMP_ZIP")" || { echo "ERROR: cannot read the zip. Nothing installed." >&2; exit 3; }
if grep -q '^l' <<< "$_entries"; then
  echo "ERROR: zip contains symlinks. Nothing installed." >&2
  exit 3
fi
unset _entries
unzip -o "$TMP_ZIP" -d "$TMP_DIR" >/dev/null
if [ -n "$(find "$TMP_DIR" -type l)" ]; then
  echo "ERROR: zip contains symlinks. Nothing installed." >&2
  exit 3
fi

# GitHub's top-level folder name differs from the ref (tags lose a leading "v",
# "/" becomes "-"), so detect it: the zip must hold exactly one top-level dir.
_tops=("$TMP_DIR"/*/)
if [ ${#_tops[@]} -ne 1 ] || [ ! -d "${_tops[0]}" ]; then
  echo "ERROR: expected exactly one top-level directory in the zip, found ${#_tops[@]}" >&2
  exit 2
fi
SRC="${_tops[0]%/}"
unset _tops

if [ -n "$EXPECT_VERSION" ] && ! grep -qF "\"$EXPECT_VERSION\"" "$SRC/setup-version.json" 2>/dev/null; then
  echo "ERROR: the package is not version $EXPECT_VERSION (setup-version.json differs). Nothing installed." >&2
  exit 2
fi

# Retired hooks: files this bundle shipped once and has since withdrawn.
# This script only REPORTS them. File deletion and settings.json registration
# removal happen together in /mxSetup Phase 5b-Retired, AFTER the proxy step
# (Phase 3): a proxy older than 1.0.9 still writes the agent_inbox buffer that
# agent_inbox_check.sh reads, so deleting the file here would leave it unread
# and the still-registered hook pointing at a missing file.
RETIRED_HOOKS=(
  "agent_inbox_check.sh"  # retired 2026-09-07, replaced by mxMCPProxy >= 1.0.9 session-inbox delivery
  "orchestrate-step-check.js"  # retired 2026-10-07, Stop-hook stdout never reaches the model
)

mkdir -p "$CLAUDE_HOME/skills" "$CLAUDE_HOME/hooks" "$CLAUDE_HOME/reference"

# Capture mx* directories via nullglob so an empty glob fails loudly instead of
# silently passing the literal "$SRC/mx*" to cp (which would error late and confuse).
shopt -s nullglob
mx_dirs=("$SRC"/mx*)
shopt -u nullglob
[ ${#mx_dirs[@]} -gt 0 ] || { echo "ERROR: no mx* directories found in $SRC — repo restructure?"; exit 2; }

# _shared/ is bundle-owned like the mx* skills but invisible to the mx* glob —
# the skills hard-reference ~/.claude/skills/_shared/*.md, so an install without
# it ships skills that cannot follow their own procedures. Appending it here
# (instead of a second cp) also routes it through the CLEAN quarantine above.
[ -d "$SRC/_shared" ] || { echo "ERROR: $SRC/_shared not found in extracted bundle — repo restructure?" >&2; exit 2; }
mx_dirs+=("$SRC/_shared")

# Opt-in pre-clean: wipe stale files inside the skills THIS BUNDLE SHIPS, before re-copy.
# Default (CLEAN unset or 0) is additive cp -r so canonical-first edits in
# ~/.claude/skills/mx*/ are preserved for users who edit there and haven't synced
# upstream yet. Only enable CLEAN=1 when you're sure you have NO local unsynced edits.
#
# The delete list is derived from the bundle ("$mx_dirs"), NEVER from the local mx* glob.
# A local mx*/ dir that this bundle does not ship is somebody else's skill — private,
# unpublished, quite possibly the only copy in existence — and is none of this
# script's business. The old `rm -rf "$CLAUDE_HOME/skills/"mx*` deleted those too:
# a flag documented as "remove stale files" silently wiped whole unversioned skill
# trees that this bundle had never installed and knew nothing about.
# And it does not delete even those: they are MOVED to a timestamped quarantine dir
# outside skills/ (so nothing there is ever loaded as a skill again). CLEAN's purpose
# — "files removed upstream must not linger" — is fully served by moving them out of
# the way, and the difference matters the day this script is wrong: a name collision
# between a future bundle skill and a private one of the same name, or simply a bug
# in the ownership logic above. Reversible beats clever.
if [ "${CLEAN:-0}" = "1" ]; then
  # PID suffix, same reasoning as the mktemp paths above: `date` only resolves to
  # the second, so two CLEAN=1 runs starting together would share one quarantine
  # dir — and `mv dir "$_quar/dir"` onto an existing dir moves it INSIDE it, so the
  # path echoed below would no longer be where the files actually are.
  _quar="$CLAUDE_HOME/.skills-removed/$(date +%Y%m%d-%H%M%S)-$$"
  echo "CLEAN=1 → moving bundle-owned mx*/ dirs out of $CLAUDE_HOME/skills/ (not deleting)"
  _moved=0
  for _d in "${mx_dirs[@]}"; do
    _name="$(basename "$_d")"
    [ -n "$_name" ] && [ "$_name" != "." ] && [ "$_name" != "/" ] || continue
    if [ -e "$CLAUDE_HOME/skills/$_name" ]; then
      mkdir -p "$_quar"
      mv "$CLAUDE_HOME/skills/$_name" "$_quar/$_name"
      _moved=$((_moved + 1))
    fi
  done
  if [ "$_moved" -gt 0 ]; then
    echo "  $_moved dir(s) moved to $_quar — delete it yourself once the install looks right."
  fi
  unset _d _name _quar _moved
fi

cp -r "${mx_dirs[@]}" "$CLAUDE_HOME/skills/"

# Bundle manifest: the ONLY runtime proof of which skills this bundle owns.
# $SRC is a temp dir that disappears after the install, so without this file no
# later tool can tell a delivered process-skill from a private one — and a name
# glob is not proof of ownership — that assumption caused the CLEAN=1 data loss.
# mxKnowledge reads it to refuse migrating a delivered skill into the DB, which
# would create a bootstrap deadlock: the empty delivered DB cannot hand back the
# very skill you need to reach the DB (knowledge-dossier spec, R19f).
# Written from "${mx_dirs[@]}" — the same array that was actually copied, never
# from a hand-kept list that would drift from what ships.
{
  echo '{'
  echo '  "_comment": "Skills owned by the mxLore bundle, written by install-skills.sh at install time. Ownership proof for tools that must not treat a delivered skill as private. Do not edit by hand.",'
  echo "  \"installed_at\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
  echo '  "skills": ['
  _first=1
  for _d in "${mx_dirs[@]}"; do
    _n="$(basename "$_d")"
    [ "$_first" = 1 ] && _first=0 || echo ','
    printf '    "%s"' "$_n"
  done
  echo ''
  echo '  ]'
  echo '}'
} > "$CLAUDE_HOME/skills/_shared/bundle-manifest.json" || {
  echo "ERROR: could not write bundle-manifest.json — migration guards cannot work without it" >&2
  exit 2
}
unset _first _d _n
echo "Bundle manifest written: ${#mx_dirs[@]} skill(s)."

# Subshell + cp -r . avoids the unquoted-glob word-split footgun of "$SRC/hooks/"*
# (the trailing * was outside quotes and would split on spaces in filenames).
# Pre-existence guards: fail loud if a repo restructure removes hooks/ or reference/
# — an empty cd would silently no-op and leave the user thinking install succeeded.
[ -d "$SRC/hooks" ] || { echo "ERROR: $SRC/hooks not found in extracted bundle — repo restructure?" >&2; exit 2; }
( cd "$SRC/hooks" && cp -r . "$CLAUDE_HOME/hooks/" )
[ -d "$SRC/reference" ] || { echo "ERROR: $SRC/reference not found in extracted bundle — repo restructure?" >&2; exit 2; }
( cd "$SRC/reference" && cp -r . "$CLAUDE_HOME/reference/" )

# Report retired hook files still on disk (see RETIRED_HOOKS above); never delete
# them here. Named files only, never a glob.
for _rh in "${RETIRED_HOOKS[@]}"; do
  if [ -f "$CLAUDE_HOME/hooks/$_rh" ]; then
    echo "NOTE: retired hook file still present: $CLAUDE_HOME/hooks/$_rh (Phase 5b-Retired removes file + settings.json registration after the proxy step)"
  fi
done
unset _rh

# Orphan report: name files that exist locally but are not in this
# bundle. hooks/ and reference/ are copied additively, so a file removed upstream
# stays on disk forever — and for a hook that means it also stays REGISTERED in
# settings.json (Phase 5b owns that file, this script never touches it), i.e. dead
# code that still executes.
#
# Report, NEVER remove. "Not in the bundle" does not mean "stale": the bundle is
# English-only and public, so German reference files and private skills are absent
# from it ON PURPOSE (see _shared/mirror-sync.md). Measured on a real install, every
# single not-in-bundle file turned out to be deliberate — an auto-prune would have
# been wrong 100% of the time. Visibility is what is missing here, not deletion.
for _sub in hooks reference; do
  [ -d "$CLAUDE_HOME/$_sub" ] && [ -d "$SRC/$_sub" ] || continue
  ( cd "$CLAUDE_HOME/$_sub" && find . -type f | LC_ALL=C sort ) > "$TMP_DIR/orph-local.txt"
  ( cd "$SRC/$_sub"         && find . -type f | LC_ALL=C sort ) > "$TMP_DIR/orph-bundle.txt"
  _orph="$(comm -23 "$TMP_DIR/orph-local.txt" "$TMP_DIR/orph-bundle.txt")"
  if [ -n "$_orph" ]; then
    echo "NOTE: $CLAUDE_HOME/$_sub/ holds files this bundle does not ship (NOT removed):"
    echo "$_orph" | sed "s|^\./|  $_sub/|"
    echo "  → some of these are local on purpose (private/non-English files). Review before deleting anything."
    # NOTE: `[ ... ] && echo` would return 1 for the reference/ pass and kill the
    # script under `set -e`. Keep this as a real if.
    if [ "$_sub" = "hooks" ]; then
      echo "  ⚡ a leftover hook may still be registered in settings.json — check Phase 5b."
    fi
  fi
done
unset _sub _orph

# Stage CLAUDE.md for Phase 5c merge (three-branch logic).
# If the repo lacks CLAUDE.md, clear any stale stage from a previous run so
# Phase 5c doesn't merge against an outdated snapshot.
cp "$SRC/CLAUDE.md" "$CLAUDE_MD_STAGE" 2>/dev/null || { echo "WARN: CLAUDE.md missing in repo — clearing stale stage"; rm -f "$CLAUDE_MD_STAGE"; }

# Setup-version client stamp: copy the bundle's setup-version.json so
# mx_session_start reports the actually-installed bundle version (admin-side
# session tracking). Missing in bundle → keep whatever is already installed.
if [ -f "$SRC/setup-version.json" ]; then
  cp "$SRC/setup-version.json" "$CLAUDE_HOME/setup-version.json"
  echo "setup-version.json stamped: $(cat "$CLAUDE_HOME/setup-version.json")"
else
  echo "WARN: setup-version.json missing in bundle — keeping existing $CLAUDE_HOME/setup-version.json"
fi

echo "Done. Skills/hooks/reference installed from $REPO_URL; CLAUDE.md staged at $CLAUDE_MD_STAGE."
echo "Package: $VERIFIED"
echo "NOTE: hook FILES copied to $CLAUDE_HOME/hooks/, but settings.json hook REGISTRATION must be done by Claude Code (Phase 5b in /mxSetup) — install-skills.sh does NOT modify settings.json."
