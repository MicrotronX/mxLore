#!/usr/bin/env node
// Institutional Memory Outcome Hook
// PostToolUse Hook: Fires after Edit/Write on source files.
// Prompts Claude to call mx_recall_outcome if a recall_id is active.
// Performance target: <50ms.

const fs = require('fs');
const path = require('path');
const os = require('os');

// B8.4: Outcome window — edits beyond this window are not linked to recall
const OUTCOME_WINDOW_MINUTES = 15;

// Shared cooldown file from recall-gate.js — contains recall timestamps
const COOLDOWN_FILE = path.join(os.tmpdir(), 'claude-recall-cooldown.json');

// Outcome-tracking file — prevents duplicate outcome prompts per file
const OUTCOME_FILE = path.join(os.tmpdir(), 'claude-recall-outcome.json');

const ENTRY_MAX_AGE_MS = 8 * 60 * 60 * 1000;

// Same key as cooldownKey() in recall-gate.js (session + full path + intent) — keep in step.
function cooldownKey(parsed, filePath, intent) {
  let p = path.resolve(filePath).replace(/\\/g, '/');
  if (process.platform === 'win32') p = p.toLowerCase();
  return `${(parsed && parsed.session_id) || 'nosession'}|${p}:${intent}`;
}

// Drops entries older than 8h; each entry expires on its own timestamp.
function pruneEntries(data) {
  const now = Date.now();
  const fresh = {};
  for (const [k, v] of Object.entries(data || {})) {
    if (typeof v === 'number' && now - v <= ENTRY_MAX_AGE_MS) fresh[k] = v;
  }
  return fresh;
}

function loadJson(filePath) {
  try {
    if (!fs.existsSync(filePath)) return {};
    return JSON.parse(fs.readFileSync(filePath, 'utf8'));
  } catch {
    // Writers are atomic (temp + rename): an unparsable file is outside damage, and
    // the next save repairs it.
    return {};
  }
}

// Temp file + rename: readers never see a half-written file.
function saveJson(filePath, data) {
  const tmp = `${filePath}.${process.pid}.tmp`;
  try {
    fs.writeFileSync(tmp, JSON.stringify(data));
    fs.renameSync(tmp, filePath);
  } catch {
    try { fs.unlinkSync(tmp); } catch { /* best-effort */ }
  }
}

// Hook payload arrives as JSON on STDIN (tool arguments under tool_input); the
// env var is only a fallback for manual tests. Same fix as recall-gate.js
// (2026-09-01): the env-only read left this hook silent on every live call.
function readHookInput() {
  try {
    if (!process.stdin.isTTY) {
      const raw = fs.readFileSync(0, 'utf8');
      if (raw && raw.trim()) return JSON.parse(raw);
    }
  } catch { /* fall through */ }
  try { return JSON.parse(process.env.CLAUDE_TOOL_INPUT || ''); } catch { return null; }
}

try {
  const parsed = readHookInput();
  if (!parsed) process.exit(0);
  const args = (parsed.tool_input && typeof parsed.tool_input === 'object') ? parsed.tool_input : parsed;
  const filePath = args.file_path || args.path || '';

  if (!filePath) process.exit(0);

  // Only trigger for source files (same filter as recall-gate.js)
  const normPath = filePath.replace(/\\/g, '/').toLowerCase();
  const isSourceFile = normPath.includes('/src/') ||
                       normPath.includes('/admin/') ||
                       normPath.includes('/skills/') ||
                       normPath.includes('/hooks/') ||
                       normPath.endsWith('.pas') ||
                       normPath.endsWith('.js') ||
                       normPath.endsWith('.ts');

  if (!isSourceFile) process.exit(0);

  // Check if there was a recent recall for this file (within outcome window)
  const cooldown = loadJson(COOLDOWN_FILE);
  const fileName = path.basename(filePath);
  const rKey = cooldownKey(parsed, filePath, 'implement');
  const recallTimestamp = cooldown[rKey];

  if (!recallTimestamp) process.exit(0);

  // B8.4: Check outcome window
  const elapsedMs = Date.now() - recallTimestamp;
  const windowMs = OUTCOME_WINDOW_MINUTES * 60 * 1000;
  if (elapsedMs > windowMs) process.exit(0);

  // Prevent duplicate outcome prompts for the same file in this session
  const outcomes = pruneEntries(loadJson(OUTCOME_FILE));
  if (outcomes[rKey]) process.exit(0);

  // Mark outcome as prompted
  outcomes[rKey] = Date.now();
  saveJson(OUTCOME_FILE, outcomes);

  // Prompt Claude to call mx_recall_outcome
  // PostToolUse plain stdout is debug-log only; context needs this JSON shape
  // (same finding as recall-gate.js, 2026-09-01).
  process.stdout.write(JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PostToolUse',
      additionalContext: `[Recall Outcome] File "${fileName}" was successfully edited. If you have an active recall_id from a previous mx_recall call for this file, call mx_recall_outcome(recall_id=<ID>, outcome='edited_after_recall') now.`
    }
  }));

} catch {
  process.exit(0);
}
