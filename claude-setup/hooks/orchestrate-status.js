#!/usr/bin/env node
// mxOrchestrate SessionStart + UserPromptSubmit Hook — reads local state.
// Active workflow → 3-line context. Empty stack → NO_WORKFLOW / JUST_COMPLETED hint
// (full text once per session). Resume/continue wording in the prompt → RESUME intent line.
// Performance target: <50ms. Silent fail on any error.

const fs = require('fs');
const path = require('path');

// Hook payload (stdin JSON, read once): prompt + session_id + cwd. Empty/invalid → {}.
function readPayload() {
  try { return JSON.parse(fs.readFileSync(0, 'utf8') || '{}'); } catch (e) { return {}; }
}
const PAYLOAD = readPayload();
// Project root: the hook may run after the model changed into a subdirectory.
const ROOT = process.env.CLAUDE_PROJECT_DIR || PAYLOAD.cwd || process.cwd();
const STATE_FILE = path.join(ROOT, '.claude', 'orchestrate-state.json');

// Atomic write: temp file + rename, so readers never see a partial file.
function atomicWrite(file, text) {
  const tmp = file + '.' + process.pid + '.tmp';
  fs.writeFileSync(tmp, text, 'utf8');
  try { fs.renameSync(tmp, file); } catch (e) { try { fs.unlinkSync(tmp); } catch (e2) { /* ignore */ } throw e; }
}

// Resume/continue intent in DE/EN. Explicit words only — avoids firing on "weiter unten".
const RESUME_RE = /^\s*(weiter|continue|fortsetzen|weitermachen)\s*[.!]?\s*$|\b(resume|pick up where|where were we|wo waren wir|mach(en)? (wir )?weiter|keep going)\b/i;

try {
  const payload = PAYLOAD;
  const prompt = String(payload.prompt || '');
  // Harness-injected prompts (task notifications, agent hand-backs) are not user intent.
  const injected = /<task-notification>|\[SYSTEM NOTIFICATION|<agent-message|<command-name>/i.test(prompt);
  if (!fs.existsSync(STATE_FILE)) process.exit(0);

  const raw = fs.readFileSync(STATE_FILE, 'utf8');
  if (!raw || !raw.trim()) process.exit(0);
  const state = JSON.parse(raw);
  // Only while the context is still empty (flag cleared by the skill) — a later
  // question that merely contains "resume" is not a second resume.
  // The flag lives in the per-project file; only the session that wrote it has an
  // empty context. Key absent = written by an older hook: keep the old behaviour.
  const flagHere = !state.context_cleared_session || state.context_cleared_session === payload.session_id;
  if (!injected && state.context_cleared_at && flagHere && RESUME_RE.test(prompt) && !/^\s*\/mxOrchestrate/i.test(prompt)) {
    console.log('[mxOrchestrate] ⚡ RESUME intent — invoke the mxOrchestrate SKILL (args "resume") FIRST, before any other tool; answer the rest of the prompt afterwards.');
  }

  // workflow_stack
  const stack = Array.isArray(state.workflow_stack) ? state.workflow_stack
    : Array.isArray(state.active_workflows) ? state.active_workflows
    : [];

  // Auto-Track: NO_WORKFLOW or JUST_COMPLETED signal when stack is empty
  if (stack.length === 0) {
    // events_log is append-ordered (newest at end). Sort by ts desc; on a ts tie the higher index (later append) wins.
    const events = state.events_log || [];
    const sortedDesc = events.map((e, i) => ({ e, i }))
      .sort((a, b) => (new Date(b.e.ts || 0) - new Date(a.e.ts || 0)) || (b.i - a.i))
      .map(x => x.e);
    const last = sortedDesc.length > 0 ? sortedDesc[0] : null;
    if (last && last.type === 'completed') {
      const completedMs = new Date(last.ts).getTime();
      const nowMs = Date.now();
      if (nowMs - completedMs < 5 * 60 * 1000) {
        console.log('[mxOrchestrate] \u26a1 JUST_COMPLETED \u2014 If this prompt is substantive work (code/fix/feature/refactor), you MUST run: /mxOrchestrate start ad-hoc "<summary>". For questions/chat/save: ignore.');
        process.exit(0);
      }
    }
    // Full directive once per Claude session (sidecar file, never the state file \u2014
    // mxOrchestrate/mxSave own that). Later prompts get a 1-line reminder.
    const seenFile = path.join(ROOT, '.claude', 'orchestrate-hook-seen.json');
    let seen = {};
    try { seen = JSON.parse(fs.readFileSync(seenFile, 'utf8')); } catch (e) { /* first run */ }
    const sid = payload.session_id || '';
    // Map keyed by session id so parallel sessions do not evict each other (last 10 kept).
    const known = (seen.no_workflow_sessions && typeof seen.no_workflow_sessions === 'object') ? seen.no_workflow_sessions : {};
    if (sid && (known[sid] || seen.no_workflow_session === sid)) {
      console.log('[mxOrchestrate] NO_WORKFLOW (substantive work \u2192 /mxOrchestrate start ad-hoc first)');
    } else {
      console.log('[mxOrchestrate] \u26a1 NO_WORKFLOW \u2014 If this prompt is substantive work (code/fix/feature/refactor), you MUST run: /mxOrchestrate start ad-hoc "<summary>". For questions/chat/save: ignore.');
      try {
        // Re-read right before writing so a parallel session's entry is kept.
        let cur = {};
        try { cur = JSON.parse(fs.readFileSync(seenFile, 'utf8')); } catch (e) { /* none */ }
        const map = (cur.no_workflow_sessions && typeof cur.no_workflow_sessions === 'object') ? cur.no_workflow_sessions : {};
        if (sid) map[sid] = Date.now();
        const kept = Object.entries(map).sort((a, b) => b[1] - a[1]).slice(0, 10);
        atomicWrite(seenFile, JSON.stringify({ no_workflow_sessions: Object.fromEntries(kept) }) + '\n');
      } catch (e) { /* ignore */ }
    }
    process.exit(0);
  }

  const active = stack[0];
  if (!active) process.exit(0);
  const parkedCount = stack.length - 1;
  const adhocCount = (state.adhoc_tasks || []).length;
  const deltas = state.state_deltas || 0;
  // Proper fix: prefer explicit last_save_summary field (written by mxSave Step 4,
  // max 200 chars, narrative pointer). Fallback to events_log ts-desc sort for backward-compat
  // with pre-fix state files.
  const events = state.events_log || [];
  const sortedEvents = events.map((e, i) => ({ e, i }))
    .sort((a, b) => (new Date(b.e.ts || 0) - new Date(a.e.ts || 0)) || (b.i - a.i))
    .map(x => x.e);
  const lastEvent = sortedEvents.length > 0 ? sortedEvents[0] : null;
  const lastAction = state.last_save_summary
    ? `mxsave: ${state.last_save_summary}`
    : (lastEvent ? `${lastEvent.type}: ${lastEvent.detail || lastEvent.wf}` : '–');

  // Team agents status
  const agents = state.team_agents || [];
  const running = agents.filter(a => a.status === 'running').length;
  const done = agents.filter(a => a.status === 'done').length;
  let teamStr = 'idle';
  if (running > 0 || done > 0) {
    const parts = [];
    if (running > 0) parts.push(`${running} running`);
    if (done > 0) parts.push(`${done} done`);
    teamStr = parts.join(', ');
  }

  // 3-line context output
  const wfName = active.name || active.id || '?';
  const step = active.current_step || 0;
  const total = active.total_steps || '?';
  const wfStatus = active.status || '?';
  console.log(`[mxOrchestrate] ${active.id} ${wfName} (${step}/${total} ${wfStatus}) | parked: ${parkedCount}`);
  // SubagentStop-hook flag: a subagent ran since the last save. Boolean, not a
  // count — surfaced so a deltas=0 line cannot read as "nothing unsaved".
  const subagentFlag = state.subagent_ran_since_save === true ? ' +subagent' : '';
  console.log(`  adhoc: ${adhocCount} | deltas since save: ${deltas}${subagentFlag} | team: ${teamStr}`);
  console.log(`  last: "${lastAction}"`);

  // Save warning, same bands as the skill's save-signal line (10 tip, 15 compact)
  if (deltas >= 15) {
    console.log(`  ⚡ ${deltas} deltas since save - /mxSave + /compact cycle recommended`);
  } else if (deltas >= 10) {
    console.log(`  ⚡ ${deltas} deltas since save - consider /mxSave soon`);
  }

  // Stack depth warning at > 3 parked
  if (parkedCount > 3) {
    console.log(`  ⚡ ${parkedCount} parked workflows — completion recommended`);
  }
} catch (e) {
  // Silent fail: corrupt JSON, missing file, any error → no output
  process.exit(0);
}
