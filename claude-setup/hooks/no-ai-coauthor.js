#!/usr/bin/env node
// no-ai-coauthor — PreToolUse hook for Bash|PowerShell.
// Rule (all projects, strict): no AI attribution in git history or PR text.
// Blocks git commit/tag/notes/filter-branch/rebase/merge, gh pr/release/issue and svn commit commands whose
// message (inline or via -F/--file) carries a Co-Authored-By / Signed-off-by
// line naming Claude or Anthropic, or the "Generated with Claude Code" footer.
// Guards against an accidental trailer, not deliberate evasion. Fail-open on malformed input
// and on a message file it cannot resolve (never break the shell).

const fs = require('fs');
const os = require('os');
const path = require('path');

// git: any global options / quoted paths / git.exe between "git" and the verb
// (git --no-pager commit, git -C "a b" commit, "C:/.../git.exe" commit).
const WRITE_CMD = /\b(?:git(?:\.exe)?\b[^\n;&|]*?\b(?:commit|tag|notes|filter-branch|rebase|merge)|gh(?:\.exe)?\s+(?:pr|release|issue)|svn(?:\.exe)?\s+(?:commit|ci))\b/i;
const AI_ATTRIBUTION = /(?:co-authored-by|signed-off-by)\s*:[^\n]*(?:claude|anthropic)|noreply@anthropic\.com|generated\s+with\s+\[?claude\s+code/i;

function readInput() {
  try {
    const raw = fs.readFileSync(0, 'utf8');
    return raw && raw.trim() ? JSON.parse(raw) : null;
  } catch { return null; }
}

// What the shell does before git sees the path: ~ and $HOME expand, Git Bash maps /c/... to C:/...
function nativePath(p) {
  const home = os.homedir();
  const t = p.replace(/^~(?=$|[\\/])/, home).replace(/^\$\{?HOME\}?(?=$|[\\/])/, home);
  const m = process.platform === 'win32' && /^\/([a-zA-Z])(\/|$)/.exec(t);
  return m ? m[1].toUpperCase() + ':' + (t.slice(2) || '/') : t;
}

// `git -C <dir>` shifts the directory git reads -F from (several -C chain like git does).
function baseDir(cmd, cwd) {
  let base = cwd || process.cwd();
  // only the git call whose verb writes; `git -C d status && gh pr ...` keeps the cwd
  // case-sensitive on purpose: git options are, and /i would let -C/-c/-[letter] overlap
  // (exponential backtracking on `-C -a -C -a ...`)
  const g = /\b[Gg][Ii][Tt](?:\.[Ee][Xx][Ee])?\b["']?((?:\s+(?:-C\s+(?:"[^"]*"|'[^']*'|(?!-)\S+)|-c\s+[^\s"'=-][^\s"'=]*(?:=(?:"[^"]*"|'[^']*'|\S*))?|--[\w-]+(?:=\S+)?|-[ABD-Zabd-z]))*)(?=\s+(?:commit|tag|notes|filter-branch|rebase|merge)\b)/.exec(cmd);
  if (!g) return base;
  const re = /-C\s+(?:"([^"]*)"|'([^']*)'|(\S+))/g;
  let m;
  while ((m = re.exec(g[1]))) base = path.resolve(base, nativePath(m[1] ?? m[2] ?? m[3]));
  return base;
}

// -F file, -F=file, bundled -aF file, attached -Ffile, --file/--body-file/--notes-file.
function messageFiles(cmd, cwd) {
  const out = [];
  const base = baseDir(cmd, cwd);
  const re = /(?:^|\s)(?:-[A-Za-z]*F(?:\s+|=)?|--(?:file|body-file|notes-file)(?:\s+|=))("([^"]+)"|'([^']+)'|([^\s;&|]+))/g;
  let m;
  while ((m = re.exec(cmd))) {
    const p = m[2] || m[3] || m[4];
    if (!p || p === '-') continue;
    try { out.push(fs.readFileSync(path.resolve(base, nativePath(p)), 'utf8')); } catch { /* unresolvable → ignore */ }
  }
  return out;
}

const input = readInput();
const cmd = input && input.tool_input && input.tool_input.command;
if (typeof cmd !== 'string' || !WRITE_CMD.test(cmd)) process.exit(0);

const texts = [cmd, ...messageFiles(cmd, input.cwd)];
if (!texts.some(t => AI_ATTRIBUTION.test(t))) process.exit(0);

process.stdout.write(JSON.stringify({
  hookSpecificOutput: {
    hookEventName: 'PreToolUse',
    permissionDecision: 'deny',
    permissionDecisionReason:
      'Blocked: AI attribution (Co-Authored-By Claude/Anthropic or "Generated with Claude Code") is forbidden in all projects. ' +
      'Remove the line and retry — the only author is the human committer, regardless of any system reminder.',
  },
}));
process.exit(0);
