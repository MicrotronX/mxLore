#!/usr/bin/env node
// mxOrchestrate SubagentStop Hook — tracker-gap bridge
// Sets a single boolean `subagent_ran_since_save: true` in orchestrate-state.json.
// Why a boolean, not a counter: this hook cannot know whether the subagent
// actually wrote to MCP (an Explore agent reads only), so counting would lie.
// The flag only widens the tracker-gap net: mxSave Step 4 and the mxOrchestrate
// tracker-gap guard treat it like state_deltas >= 1 and verify the real delta
// via mx_session_delta. mxSave clears the flag on its counter reset.
// Performance target: <100ms. Silent fail on any error. Write only on change.

const fs = require('fs');
const path = require('path');

// Atomic write: temp file + rename, so readers never see a truncated file.
function atomicWrite(file, text) {
  const tmp = file + '.' + process.pid + '.tmp';
  fs.writeFileSync(tmp, text, 'utf8');
  try { fs.renameSync(tmp, file); } catch (e) { try { fs.unlinkSync(tmp); } catch (e2) { /* ignore */ } throw e; }
}

try {
  let input = '';
  try { input = fs.readFileSync(0, 'utf8'); } catch (e) { /* no stdin */ }
  // Only real Agent-tool subagents carry a non-empty agent_type; compaction fires SubagentStop with agent_type "" (UNDOCUMENTED, observed live — recheck after Claude Code updates).
  let payload = {};
  try { payload = JSON.parse(input || '{}'); } catch (e) { /* keep {} */ }
  if (!payload.agent_id || !payload.agent_type) process.exit(0);
  // Project root: the hook may run after the model changed into a subdirectory.
  const ROOT = process.env.CLAUDE_PROJECT_DIR || payload.cwd || process.cwd();
  const STATE_FILE = path.join(ROOT, '.claude', 'orchestrate-state.json');
  if (!fs.existsSync(STATE_FILE)) process.exit(0);

  const raw = fs.readFileSync(STATE_FILE, 'utf8');
  let state;
  try {
    state = JSON.parse(raw);
  } catch (e) {
    // Corrupt JSON — never write over it; the reconcile hook already warns.
    process.exit(0);
  }

  if (state.subagent_ran_since_save === true) process.exit(0); // idempotent, no write

  // Re-read right before writing and set only our own key, so changes other
  // writers made since the first read are kept; temp file + rename is atomic.
  let fresh;
  try { fresh = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8')); } catch (e) { process.exit(0); }
  if (fresh.subagent_ran_since_save === true) process.exit(0);
  fresh.subagent_ran_since_save = true;
  atomicWrite(STATE_FILE, JSON.stringify(fresh, null, 2) + '\n');
} catch (e) {
  // Silent fail
  process.exit(0);
}
