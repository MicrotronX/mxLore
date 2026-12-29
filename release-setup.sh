#!/usr/bin/env bash
# Publish the skill package of MicrotronX/mxLore-skills as release setup-<version>
# and print the two INI values for the server.
#
# Usage: bash release-setup.sh [--dry-run] [path to the mxLore-skills checkout]
# Order: commit + push mxLore-skills -> this script -> SetupVersion + SetupSha256
# in mxLoreMCP.ini -> restart the server.
#
# --dry-run builds the zip and prints its checksum, uploads nothing.
set -euo pipefail

DRY=0
if [ "${1:-}" = "--dry-run" ]; then DRY=1; shift; fi
ROOT="$(cd "$(dirname "$0")" && pwd)"
SKILLS="${1:-$ROOT/../mxLore-skills}"
REPO="MicrotronX/mxLore-skills"
ASSET="mxLore-skills.zip"

fail() { echo "ERROR: $*" >&2; exit 1; }

COMMIT="$(git -C "$SKILLS" rev-parse HEAD)" || fail "$SKILLS is not a git checkout"
VERSION="$(git -C "$SKILLS" show HEAD:setup-version.json | sed -n 's/.*"version"[^"]*"\([0-9.]*\)".*/\1/p')"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "no valid version in setup-version.json"
TAG="setup-$VERSION"

# Claude Code runs !`text` and ```! blocks in a SKILL.md as shell commands while
# loading it; a failing one aborts the skill. No skill uses that on purpose.
RC=0; git -C "$SKILLS" grep -nE '(^|[[:space:]])!`|```!' "$COMMIT" -- '*SKILL.md' || RC=$?
[ "$RC" = 1 ] || fail "a SKILL.md contains text that runs as a shell command (see above), or the check failed (exit $RC)"

if [ "$DRY" = 0 ]; then
  # Only what is public can be released
  REMOTE="$(git -C "$SKILLS" ls-remote origin refs/heads/main | cut -f1)"
  [ "$REMOTE" = "$COMMIT" ] || fail "HEAD $COMMIT is not origin/main ($REMOTE). Push first."
  if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
    fail "release $TAG exists. Never replace a published package: bump setup-version.json."
  fi
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
# autocrlf off: git archive would otherwise convert line endings on Windows
git -C "$SKILLS" -c core.autocrlf=false archive --format=zip --prefix=mxLore-skills/ "$COMMIT" > "$TMP/$ASSET"
SHA="$(sha256sum < "$TMP/$ASSET" | cut -d' ' -f1)"
echo "Package: $TAG, commit $COMMIT, $(wc -c < "$TMP/$ASSET") bytes"

if [ "$DRY" = 1 ]; then
  echo "Dry run, nothing uploaded. SHA-256: $SHA"
  exit 0
fi

gh release create "$TAG" -R "$REPO" --target "$COMMIT" --title "$TAG" \
  --notes "Skill package for /mxSetup. SHA-256: $SHA" "$TMP/$ASSET"

# What counts is the file developers will get, not the local one
mkdir "$TMP/check"
URL="https://github.com/$REPO/releases/download/$TAG/$ASSET"
curl -fL --proto '=https' --proto-redir '=https' --retry 5 --retry-all-errors -o "$TMP/check/$ASSET" "$URL" \
  || fail "$TAG is published, but the check download failed. Download $URL yourself; use the INI values only if its SHA-256 is $SHA."
GOT="$(sha256sum < "$TMP/check/$ASSET" | cut -d' ' -f1)"
[ "$GOT" = "$SHA" ] || fail "downloaded file differs (local $SHA, download $GOT). Do not enter it in the INI."

echo
echo "Published and checked. In mxLoreMCP.ini, section [Server]:"
echo "SetupVersion=$VERSION"
echo "SetupSha256=$SHA"
