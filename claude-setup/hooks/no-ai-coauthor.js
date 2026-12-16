#!/usr/bin/env node
// no-ai-coauthor — PreToolUse hook for Bash|PowerShell.
// Rule (all projects, strict): no AI attribution in git history or PR text.
// Blocks git commit / git tag / gh pr / gh release / svn commit commands whose
// message (inline or via -F/--file) carries a Co-Authored-By / Signed-off-by
// line naming Claude or Anthropic, or the "Generated with Claude Code" footer.
// Fail-open on malformed input (never break the shell).

const fs = require('fs');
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

function messageFiles(cmd, cwd) {
  const out = [];
  const re = /(?:^|\s)(?:-F|--file|--body-file|--notes-file)(?:\s+|=)("([^"]+)"|'([^']+)'|(\S+))/g;
  let m;
  while ((m = re.exec(cmd))) {
    const p = m[2] || m[3] || m[4];
    if (!p || p === '-') continue;
    try { out.push(fs.readFileSync(path.resolve(cwd || process.cwd(), p), 'utf8')); } catch { /* unreadable → ignore */ }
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
