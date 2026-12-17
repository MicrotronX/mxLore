#!/usr/bin/env node
// env-guard — PreToolUse hook for Bash|PowerShell.
// Rule: values inside .env files (.env, *.env, .env.*) must never reach the
// context window. permissions.deny Read(//**/.env…) already covers Read/Grep
// and the shell file commands Claude Code recognises; this hook closes the
// rest of the shell: interpreters (python/php/node/perl), `source`, `while read`,
// redirects — anything that can echo a value.
//
// Decision: a command is DENIED when it mentions a token whose basename looks
// like an .env file AND (the file exists | the token is a glob | it cannot be
// resolved), UNLESS every command segment is either the allow-listed helper
// (env-keys.sh — prints key names + value lengths only) or a pure
// file-management verb that never prints content.
// Fail-closed on .env tokens, fail-open on malformed input (never break the shell).
//
// Detection runs on three views of the command, so quoting and substitution cannot hide
// a name: the raw text, the text with quotes/backslash-escapes removed (`.en""v`), and the
// text with every `$(...)`/backtick block replaced by a `$SUB` marker (`"$(pwd)"/.env`
// becomes `$SUB/.env`, an unresolvable path). A glob token is matched against the real
// directory entries. Any segment that carries a command substitution is never "safe".
//
// Local extension (never shipped, never overwritten by an update):
//   ~/.claude/env-guard.local.json  {"patterns": ["\\.mykey$"], "tools": ["mytool.exe"]}
// patterns = extra case-insensitive regexes on the basename, guarded like .env files;
// tools = programs that may take such a file as an argument.

const fs = require('fs');
const path = require('path');
const os = require('os');

const ENV_BASENAME = /^(?:\.env|[^\\/]+\.env|\.env\.[A-Za-z0-9_.-]+)$/i;
const LOCAL_FILE = path.join(os.homedir(), '.claude', 'env-guard.local.json');
let LOCAL_PATTERNS = [];
let LOCAL_TOOLS = new Set();
try {
  if (fs.existsSync(LOCAL_FILE)) {
    const cfg = JSON.parse(fs.readFileSync(LOCAL_FILE, 'utf8'));
    // one bad pattern must not drop the others: compile each on its own
    for (const x of (cfg.patterns || [])) {
      try { LOCAL_PATTERNS.push(new RegExp(x, 'i')); }
      catch { process.stderr.write(`env-guard: invalid pattern in ${LOCAL_FILE}: ${x}\n`); }
    }
    LOCAL_TOOLS = new Set((cfg.tools || []).map(x => String(x).toLowerCase()));
  }
} catch {
  process.stderr.write(`env-guard: ${LOCAL_FILE} unreadable — only the built-in .env rules apply\n`);
}

function isGuardedName(base) {
  // Windows ignores trailing dots/spaces and the `::$DATA` stream suffix.
  const b = base.replace(/::?\$data$/i, '').replace(/[. ]+$/, '');
  return ENV_BASENAME.test(b) || LOCAL_PATTERNS.some(re => re.test(b));
}

// Git-Bash hands `/c/Users/...` paths to a native Windows node: map them to `C:/Users/...`.
// Without this, a posix-style payload cwd made every relative existsSync miss (fail-open).
function nativePath(p) {
  if (process.platform !== 'win32' || !/^\/[a-zA-Z](\/|$)/.test(p || '')) return p;
  return p[1].toUpperCase() + ':' + (p.slice(2) || '/');
}

function globToRegex(g) {
  let re = '';
  for (let i = 0; i < g.length; i++) {
    const c = g[i];
    if (c === '*') re += '[^/]*';
    else if (c === '?') re += '[^/]';
    else if (c === '[') {
      const j = g.indexOf(']', i + 1);
      if (j < 0) { re += '\\['; continue; }
      re += '[' + g.slice(i + 1, j).replace(/^!/, '^') + ']';
      i = j;
    } else re += c.replace(/[.+^${}()|\\]/g, '\\$&');
  }
  return new RegExp('^' + re + '$', 'i');
}
const SAFE_VERBS = new Set([
  'ls', 'dir', 'rm', 'test', '[', '[[', 'stat', 'wc', 'cksum',
  'md5sum', 'sha1sum', 'sha256sum', 'touch', 'chmod', 'chown', 'icacls', 'mkdir', 'rmdir',
  'cd', 'pushd', 'popd', 'file', 'du', 'realpath', 'readlink', 'basename', 'dirname',
  'remove-item', 'rename-item', 'test-path', 'get-item',
  'get-childitem', 'new-item', 'set-location', 'gci', 'del', 'ren',
]);
// copy/move verbs: allowed only when the destination is itself an .env file or a directory
// (blocks `cp x.env /dev/stdout`, `cp x.env out.txt && cat out.txt`)
const COPY_VERBS = new Set(['cp', 'mv', 'copy', 'move', 'copy-item', 'move-item']);
// VCS verbs: only subcommands that never print file content (no show/diff/log/cat/blame/grep)
const VCS_VERBS = new Set(['git', 'svn']);
const VCS_SAFE_SUB = new Set(['add', 'rm', 'mv', 'status', 'st', 'commit', 'ci', 'ls-files',
  'check-ignore', 'update-index', 'restore', 'checkout', 'reset', 'revert', 'propset', 'info']);
const HELPER = 'env-keys.sh';

function readInput() {
  try {
    const raw = fs.readFileSync(0, 'utf8');
    if (raw && raw.trim()) return JSON.parse(raw);
  } catch { /* fall through */ }
  try { return JSON.parse(process.env.CLAUDE_TOOL_INPUT || '{}'); } catch { return {}; }
}

function deny(reason) {
  process.stdout.write(JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PreToolUse',
      permissionDecision: 'deny',
      permissionDecisionReason: reason,
    },
  }));
  process.exit(0);
}

function expandHome(t) {
  if (t.startsWith('~')) return path.join(os.homedir(), t.slice(1));
  return t.replace(/^\$HOME(?=[\\/])/, os.homedir()).replace(/^\$\{HOME\}(?=[\\/])/, os.homedir());
}

// Glob token: could it match a guarded file? Known directory -> its real entries decide.
// Unknown directory (after a `cd`, a glob/variable in the directory part, or unreadable)
// -> decided by the name part alone: `*.sh` cannot match a guarded name, `.e*` or `*` can.
// Code text that merely contains glob characters (`a[:50]`, `/* comment */`) has a name
// part that matches no guarded name, so it passes.
function globHitsGuarded(tok, cwd) {
  const norm = expandHome(tok).replace(/\\/g, '/');
  const cut = norm.lastIndexOf('/') + 1;
  const base = norm.slice(cut);
  const dirPart = norm.slice(0, cut);
  if (!base) return false;                         // `*/`, `src/*/`: no file name part
  const re = globToRegex(base);
  const couldMatch = () => {
    const samples = ['.env', 'a.env', '.env.local', '.env.production'];
    if (samples.some(n => re.test(n) && (base.startsWith('.') || !n.startsWith('.')))) return true;
    // local patterns: test the glob's literal form (`*.key` -> `x.key`)
    const literal = base.replace(/\[[^\]]*\]|[*?]/g, 'x');
    return LOCAL_PATTERNS.some(p => p.test(literal));
  };
  if (/[*?\[$]/.test(dirPart)) return couldMatch();
  if (cwdChanged && !path.isAbsolute(dirPart || '.')) return couldMatch();
  try {
    const d = nativePath(dirPart);
    const dir = d ? (path.isAbsolute(d) ? d : path.join(cwd, d)) : cwd;
    return fs.readdirSync(dir).some(n => re.test(n) && isGuardedName(n) &&
      (base.startsWith('.') || !n.startsWith('.')));
  } catch { return couldMatch(); }
}

function isEnvToken(tok, cwd) {
  const base = path.basename(tok.replace(/\\/g, '/'));
  if (/[*?\[]/.test(base)) return globHitsGuarded(tok, cwd);
  if (!isGuardedName(base)) return false;
  if (/[*?\[]/.test(tok)) return true;            // glob in the directory part -> closed
  if (/^[^:\\/]{2,}:/.test(tok)) return true;      // `HEAD:path`, `rev:path` → VCS object → closed
  let t = expandHome(tok);
  if (process.platform === 'win32') t = t.replace(/[. ]+$/, '');  // Windows opens `.env.` as `.env`
  if (/\$/.test(t)) return true;                   // unresolved variable → closed
  if (process.platform === 'win32' && t.startsWith('/')) {
    const m = /^\/([a-zA-Z])(\/|$)/.exec(t);       // Git-Bash `/c/Users/...` → `C:/Users/...`
    if (m) t = m[1].toUpperCase() + ':' + t.slice(2);
    else return true;                              // `/tmp/...`, `/home/...` → cannot resolve → closed
  }
  if (!path.isAbsolute(t) && cwdChanged) return true; // `cd X && cat .env` → relative to unknown dir → closed
  try {
    const p = path.isAbsolute(t) ? t : path.join(cwd || process.cwd(), t);
    return fs.existsSync(p) && fs.statSync(p).isFile();
  } catch { return true; }
}
let cwdChanged = false;

function segments(cmd) {
  // split on command separators; strip subshell parens; keep it simple
  return cmd.split(/&&|\|\||;|\||\n/).map(s => s.replace(/^[\s(]+|[\s)]+$/g, '')).filter(Boolean);
}

function verbOf(seg) {
  const words = seg.split(/\s+/).filter(Boolean);
  let i = 0;
  while (i < words.length && /^[A-Za-z_][A-Za-z0-9_]*=/.test(words[i])) i++; // env assignments
  const w = (words[i] || '').replace(/^["']|["']$/g, '');
  return { verb: path.basename(w.replace(/\\/g, '/')).toLowerCase(), words: words.slice(i) };
}

function isHelper(v) {
  if (v.words.length < 2) return false;
  const prog = v.verb;
  const script = v.words[1].replace(/^["']|["']$/g, '').replace(/\\/g, '/');
  return (prog === 'bash' || prog === 'sh') && path.basename(script) === HELPER;
}

try {
  const input = readInput();
  const tool = input.tool_name || '';
  if (tool !== 'Bash' && tool !== 'PowerShell') process.exit(0);
  const cmd = (input.tool_input && input.tool_input.command) || '';
  if (!cmd) process.exit(0);
  const cwd = nativePath(input.cwd || process.cwd());
  cwdChanged = /(^|[\s;&|(])(cd|pushd|set-location|sl)\s/i.test(cmd);

  // candidate tokens from three views (see header): raw, unquoted, substitution-masked.
  // Known false positive, kept on purpose: a quoted or backslash-escaped `*` (e.g. a grep regex
  // `'\*\*x'`) is read as a glob. It cannot be relaxed per token: the quoted string may be
  // interpreter code (`python -c "glob('*')"`, `node -e "globSync('.e\*')"`) or a `find -name`
  // pattern that the called program expands itself. Workaround: grep -F, or the Edit/Read tools.
  const split = c => c.split(/[\s"'`<>|;&()=]+/).filter(Boolean);
  const unquoted = cmd.replace(/\\(?=[^\s\\/])/g, '').replace(/["']/g, '');
  const masked = cmd.replace(/\$\([^()]*\)|`[^`]*`/g, '$SUB');
  const all = [...split(cmd), ...split(unquoted), ...split(masked)];
  // attached option value: `commit -F.env` / `-aF.env` reads the file named after the F
  const tokens = [...new Set([...all, ...all.map(t => t.replace(/^-[A-Za-z]*F(?=.)/, ''))])];
  const hits = tokens.filter(t => isEnvToken(t, cwd));
  if (hits.length === 0) process.exit(0);

  const segs = segments(cmd);
  const unq = w => w.replace(/^["']|["']$/g, '');
  const isSafe = (seg) => {
    const v = verbOf(seg);
    // command substitution can print anything — checked before every allowance, the helper included
    if (/\$\(|`/.test(seg)) return false;
    // never feed a guarded file via an input redirect
    if (seg.split('<').slice(1).some(x => isEnvToken((x.trim().split(/\s+/)[0] || '').replace(/["']/g, ''), cwd))) return false;
    if (isHelper(v)) return true;
    if (LOCAL_TOOLS.has(v.verb) || LOCAL_TOOLS.has(v.verb + '.exe')) return true;  // locally sanctioned tool
    // options that read file NAMES from a file print those lines in their error messages
    if (/(^|\s)(--files0-from|--files-from|--pathspec-from-file)(=|\s|$)/.test(seg)) return false;
    if (v.verb === 'file' && /(^|\s)-[A-Za-z]*f/.test(seg)) return false;
    if (SAFE_VERBS.has(v.verb)) return true;
    // write-only: `echo 'KEY=' >> x.env` / `printf ... > x.env` — the .env appears ONLY as
    // output-redirect target (Write/Edit tools are blocked by the Read deny, so this is the
    // sanctioned way to create/append an .env). Anything before the `>` must be env-free.
    if (v.verb === 'echo' || v.verb === 'printf') {
      const before = seg.split(/>+/)[0];
      const pre = before.split(/[\s"'`<|;&()=]+/).filter(Boolean);
      return !pre.some(t => isEnvToken(t, cwd)) && !/\$\(|`/.test(before);
    }
    if (VCS_VERBS.has(v.verb)) {
      // first non-option word, skipping values of `-c k=v` / `-C dir` / `--git-dir x`
      let sub = '';
      for (let i = 1; i < v.words.length; i++) {
        const w = v.words[i];
        if (/^-(c|C|-git-dir|-work-tree|-namespace)$/.test(w)) { i++; continue; }
        if (w.startsWith('-')) continue;
        sub = w.toLowerCase(); break;
      }
      // -F/--file <file> on any VCS verb: commit/ci/propset store that file's content in history
      // (git log / svn propget print it later) — with a guarded token in the segment that is a
      // read, not a safe verb.
      // add/restore/checkout/reset/stash -p|--patch|-i|--interactive print the file's hunks.
      // Quoted text (a -m message) is data, not flags.
      const flags = seg.replace(/"(?:[^"\\]|\\.)*"|'[^']*'/g, ' ');
      const hunks = /^(add|restore|checkout|reset|stash)$/.test(sub) &&
        /(^|\s)(--patch|--interactive|-[A-Za-z]*[pi][A-Za-z]*)(\s|=|$)/.test(flags);
      if ((hunks || /(^|\s)(--file(=|\s|$)|-[A-Za-z]*F)/.test(flags)) &&
          seg.split(/[\s"'`<>|;&()=]+/).filter(Boolean).some(t => isEnvToken(t.replace(/^-[A-Za-z]*F/, ''), cwd))) return false;
      return VCS_SAFE_SUB.has(sub);
    }
    if (COPY_VERBS.has(v.verb)) {
      const args = v.words.slice(1).filter(w => !w.startsWith('-'));
      const dest = unq(args[args.length - 1] || '');
      if (!dest || /^\/dev\//i.test(dest) || /^(con|prn|nul)$/i.test(dest)) return false;
      if (ENV_BASENAME.test(path.basename(dest.replace(/\\/g, '/')))) return true;
      try {
        const p = path.isAbsolute(expandHome(dest)) ? expandHome(dest) : path.join(cwd, dest);
        return fs.existsSync(p) && fs.statSync(p).isDirectory();
      } catch { return false; }
    }
    return false;
  };
  const offending = segs.find(seg => !isSafe(seg));
  if (!offending) process.exit(0);

  deny(`env-guard: "${hits[0]}" is a guarded file (.env or a local env-guard pattern) — contents must never enter the context (chat/MCP/agent messages). ` +
       `Allowed: key names, empty/filled, value length, equal/unequal via ` +
       `bash ~/.claude/hooks/${HELPER} <file> [--cmp KEY_A KEY_B]. ` +
       `Blocked segment: "${offending.slice(0, 80)}"`);
} catch {
  process.exit(0); // fail-open on hook errors; the permissions.deny layer still holds
}
