#!/usr/bin/env bash
# Tests for install-skills.sh, install-proxy.sh and the connect page command.
# No network, no real ~/.claude: curl and uname are stubs, HOME and CLAUDE_HOME
# point into a temp dir. Needs bash, unzip, node, python.
# Usage: bash tests/installer-tests.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
S="$ROOT/claude-setup/skills/mxSetup/scripts"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $1"; [ -f "$T/out" ] && sed 's/^/     /' "$T/out" | tail -8; }
check() { local n="$1"; shift; if "$@"; then ok "$n"; else bad "$n"; fi; }

# --- stubs: curl copies $FAKE_FILE to -o and logs the URL; uname from env ---
mkdir -p "$T/bin"
cat > "$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in
  -o) out="$2"; shift;; --proto|--proto-redir|--retry|--max-time|--connect-timeout) shift;;
  -*) ;; *) url="$1";; esac; shift; done
echo "$url" >> "$CURL_LOG"
[ -n "${FAKE_FILE:-}" ] || exit 22
cp "$FAKE_FILE" "$out"
EOF
cat > "$T/bin/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in -m) echo "${FAKE_M:-x86_64}";; *) echo "${FAKE_S:-MINGW64_NT}";; esac
EOF
chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH" CURL_LOG="$T/urls" TMPDIR="$T"

# --- bundles ---------------------------------------------------------------
cat > "$T/mk.py" <<'EOF'
import sys, zipfile
out, kind = sys.argv[1], sys.argv[2]
top = 'mxLore-skills/'
with zipfile.ZipFile(out, 'w') as z:
    for n, c in {'mxDemo/SKILL.md': 'new', '_shared/a.md': 'a', 'hooks/h.js': '//', 'reference/r.md': 'r',
                 'CLAUDE.md': 'rules', 'setup-version.json': '{"version": "9.9.9"}'}.items():
        z.writestr(top + n, c)
    if kind == 'slip': z.writestr('../evil.txt', 'x')
    if kind == 'abs': z.writestr('/evil.txt', 'x')
    if kind == 'link':
        i = zipfile.ZipInfo(top + 'mxDemo/out'); i.create_system = 3; i.external_attr = 0o120777 << 16
        z.writestr(i, '../../..')
    if kind == 'inner': z.writestr(top + 'mxDemo/../../../evil.txt', 'x')
EOF
for k in good slip abs inner link; do python "$T/mk.py" "$T/$k.zip" "$k"; done
sha() { sha256sum < "$1" | cut -d' ' -f1; }
fresh() { rm -rf "$T/home"; mkdir -p "$T/home/.claude/skills/mxDemo"; echo old > "$T/home/.claude/skills/mxDemo/SKILL.md"; : > "$CURL_LOG"; }
snap() { (cd "$T/home/.claude" && find . -type f -exec sha256sum {} + | sort -k2); }
# skills <file> [VAR=x ...] -> RC
skills() { local f="$1"; shift; env HOME="$T/home" CLAUDE_HOME="$T/home/.claude" FAKE_FILE="$f" "$@" bash "$S/install-skills.sh" > "$T/out" 2>&1; RC=$?; }
untouched() { [ "$(snap)" = "$BEFORE" ]; }
rejected() { [ "$RC" = "$1" ] && untouched; }

GOOD="$(sha "$T/good.zip")"
fresh; skills "$T/good.zip" SETUP_VERSION=9.9.9 SETUP_SHA256="$GOOD"
check "AC1 matching checksum installs"        [ "$RC" = 0 ]
check "AC1 version stamped"                   grep -q 9.9.9 "$T/home/.claude/setup-version.json"
check "AC1 skill replaced"                    grep -q new "$T/home/.claude/skills/mxDemo/SKILL.md"
check "AC1 reports verified"                  grep -q "Package: verified" "$T/out"
check "release URL of that version"           grep -qx "https://github.com/MicrotronX/mxLore-skills/releases/download/setup-9.9.9/mxLore-skills.zip" "$CURL_LOG"
check "AC8 CLAUDE.md staged under CLAUDE_HOME" [ -f "$T/home/.claude/mxLore-skills-CLAUDE.md" ]
fresh; skills "$T/good.zip" SETUP_VERSION=9.9.9 SETUP_SHA256="$(echo "$GOOD" | tr a-f A-F)"
check "uppercase checksum accepted"           [ "$RC" = 0 ]

cp "$T/good.zip" "$T/tampered.zip"; printf 'X' | dd of="$T/tampered.zip" bs=1 seek=60 conv=notrunc 2>/dev/null
fresh; BEFORE="$(snap)"
skills "$T/tampered.zip" SETUP_VERSION=9.9.9 SETUP_SHA256="$GOOD";            check "AC2 changed byte rejected" rejected 3
skills "$T/tampered.zip" SETUP_VERSION=9.9.9 SETUP_SHA256="$GOOD" ALLOW_UNVERIFIED=1; check "mismatch rejected even with the switch" rejected 3
skills "$T/good.zip" SETUP_VERSION=9.9.9;                                     check "AC3/AC9 no checksum stops" rejected 4
check "AC3 nothing downloaded without checksum" [ "$(wc -l < "$CURL_LOG")" = 2 ]
skills "$T/good.zip" SETUP_VERSION=9.9.9 SETUP_SHA256=abc;                    check "malformed checksum stops" rejected 2
skills "$T/good.zip" SETUP_VERSION=9.9.9 SETUP_SHA256=abc ALLOW_UNVERIFIED=1; check "malformed checksum stops with the switch" rejected 2
skills "$T/good.zip" SETUP_VERSION='1/../../x' SETUP_SHA256="$GOOD";          check "malformed version stops" rejected 2
skills "$T/good.zip" SETUP_VERSION=9.9.8 SETUP_SHA256="$GOOD";                check "package of another version rejected" rejected 2
skills "" SETUP_VERSION=9.9.9 SETUP_SHA256="$GOOD";                           check "missing release stops" rejected 1
for k in slip abs inner link; do
  skills "$T/$k.zip" SETUP_VERSION=9.9.9 SETUP_SHA256="$(sha "$T/$k.zip")";   check "AC4 unsafe entry ($k) rejected" rejected 3
done
check "AC4 nothing written outside"           [ -z "$(find "$T" -name evil.txt)" ]
fresh; skills "$T/good.zip" ALLOW_UNVERIFIED=1
check "AC3 switch installs"                   [ "$RC" = 0 ]
check "AC3 reports NOT VERIFIED"              grep -q "NOT VERIFIED" "$T/out"
check "AC3 source is main"                    grep -qx "https://github.com/MicrotronX/mxLore-skills/archive/refs/heads/main.zip" "$CURL_LOG"
check "no temp files left"                    [ -z "$(find "$T" -maxdepth 1 \( -name 'install-skills.*' -o -name 'mxLore-skills.*' \))" ]

# --- proxy -----------------------------------------------------------------
head -c 200000 /dev/zero > "$T/proxy.bin"; PSHA="$(sha "$T/proxy.bin")"; WRONG="$(printf 'a%.0s' {1..64})"
proxy() { env HOME="$T/home" CLAUDE_HOME="$T/home/.claude" FAKE_FILE="$T/proxy.bin" "$@" bash "$S/install-proxy.sh" > "$T/out" 2>&1; RC=$?; }
for p in win arm64 amd64; do
  case $p in
    win)   E=(FAKE_S=MINGW64_NT PROXY_URL=https://x/p); V=EXPECTED_SHA256; F=mxMCPProxy.exe;;
    arm64) E=(FAKE_S=Darwin FAKE_M=arm64 PROXY_URL_DARWIN_ARM64=https://x/a); V=EXPECTED_SHA256_DARWIN_ARM64; F=mxMCPProxy;;
    amd64) E=(FAKE_S=Darwin FAKE_M=x86_64 PROXY_URL_DARWIN_AMD64=https://x/i); V=EXPECTED_SHA256_DARWIN_AMD64; F=mxMCPProxy;;
  esac
  fresh; echo oldproxy > "$T/home/.claude/$F"; BEFORE="$(snap)"
  proxy "${E[@]}" "$V=$WRONG";               check "AC7 $p wrong checksum, old proxy stays" rejected 3
  proxy "${E[@]}";                           check "$p no checksum stops, old proxy stays" rejected 4
  proxy "${E[@]}" "$V=$PSHA";                check "$p matching checksum installs" cmp -s "$T/proxy.bin" "$T/home/.claude/$F"
  echo oldproxy > "$T/home/.claude/$F"
  proxy "${E[@]}" ALLOW_UNVERIFIED=1;        check "$p switch installs" cmp -s "$T/proxy.bin" "$T/home/.claude/$F"
done

# --- shasum instead of sha256sum (macOS) -------------------------------------
if command -v shasum >/dev/null 2>&1; then
  sed 's/command -v sha256sum/command -v no-such-tool/' "$S/install-skills.sh" > "$T/mac.sh"
  fresh; env HOME="$T/home" CLAUDE_HOME="$T/home/.claude" FAKE_FILE="$T/good.zip" SETUP_VERSION=9.9.9 SETUP_SHA256="$GOOD" bash "$T/mac.sh" > "$T/out" 2>&1
  check "shasum fallback installs" [ "$?" = 0 ]
else echo "skip shasum fallback (no shasum here)"; fi

# --- connect page command (AC12) -----------------------------------------------
cat > "$T/cmd.js" <<'EOF'
const src = require('fs').readFileSync(process.argv[2], 'utf8');
const m = src.match(/function buildVerifiedBootstrap[\s\S]*?\n  }\n/);
process.stdout.write(eval('(' + m[0] + ')')(process.argv[3], process.argv[4]));
EOF
cmd() { node "$T/cmd.js" "$ROOT/admin/www/js/connect.js" "$1" "$2"; }
run() { env HOME="$T/home" FAKE_FILE="$1" bash -c "$2" > "$T/out" 2>&1; }
C="$(cmd 9.9.9 "$GOOD")"
fresh; run "$T/good.zip" "$C"
check "AC12 matching checksum installs"       grep -q new "$T/home/.claude/skills/mxDemo/SKILL.md"
fresh; BEFORE="$(snap)"; run "$T/tampered.zip" "$C"
check "AC12 wrong checksum installs nothing"  untouched
check "AC12 says so"                          grep -q "nothing installed" "$T/out"
check "AC12 no command without checksum"      [ -z "$(cmd 9.9.9 '')" ]
check "AC12 no command for a bad version"     [ -z "$(cmd '1; rm -rf x' "$GOOD")" ]

# --- skill text ------------------------------------------------------------------
# Claude Code runs !`text` (line start or after whitespace) and ```! blocks in a
# SKILL.md as shell commands while loading it; a failing one aborts the skill.
# No skill here uses that on purpose.
grep -nE '(^|[[:space:]])!`|```!' "$ROOT"/claude-setup/skills/*/SKILL.md > "$T/out"; RC=$?
check "no SKILL.md text runs as a shell command" [ "$RC" = 1 ]

echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]
