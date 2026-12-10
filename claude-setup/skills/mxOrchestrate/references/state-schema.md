# mxOrchestrate State File Schema (v3)

State file: `.claude/orchestrate-state.json`. Owned by mxOrchestrate.

## Single-writer assumption (cross-skill invariant)

state.json has one logical writer per /mxSave or /mxOrchestrate invocation, but writes can overlap (e.g. /mxSave while an auto-invoke fires from another tool-call). ⚡ Rule: Read-Modify-Write before EVERY state.json write — re-read immediately before the write, change only own keys, preserve concurrent increments (e.g. `state_deltas` added on disk since the snapshot). Hooks follow the same rule (re-read, merge own keys, write temp file + rename). Detail → `~/.claude/skills/mxSave/references/state-write-semantics.md`.

## Schema v3 (additive over v2 — the MCP-first step-update spec + token-efficiency-pass-v1)

```json
{
  "schema_version": 3,
  "session_id": "<int|null>",
  "workflow_stack": [{"id","name","doc_id","doc_revision","status","current_step","total_steps","started","unsynced"}],
  "adhoc_tasks": [{"note","created","origin_workflow","mcp_note_id","status"}],
  "team_agents": [{"id","task","origin_workflow","spawned","status","workflow_id"}],
  "state_deltas": "<int>",
  "last_save_deltas": "<int>",
  "last_save": "<ISO|null>",
  "last_save_summary": "<string|null>",
  "last_save_session_note_doc_id": "<int|null>",
  "last_pruned": "<ISO|null>",
  "last_reconciliation": "<ISO|null>",
  "events_log": [{"ts","type","wf","detail","synced"}]
}
```

## Timestamp base ⚡ (every ISO field in this file)

All timestamps are **true UTC** with a `Z` suffix — never local time wearing a `Z`.
Covers `last_save`, `last_reconciliation`, `last_pruned`, `events_log[*].ts`,
`workflow_stack[*].started`, `adhoc_tasks[*].created`, `team_agents[*].spawned`,
`context_cleared_at`, `last_schema_repair`.

Produce it, do not estimate it: `date -u +%Y-%m-%dT%H:%M:%SZ`. The chat-visible clock and
plain `date` are local time; stamping those with a `Z` mislabels them.

**Why this is load-bearing:** the tracker-gap guard passes `last_save` straight into
`mx_session_delta(since=…)`. The server reads the `Z` as UTC and converts into the DB's
local time (`MxParseSince`, `mx.Errors.pas`; a value without zone is taken as server-local). A local timestamp labelled
`Z` thus lands `UTC_OFFSET` hours in the **future**: the cutoff outruns every real change,
`total_changes` returns `0`, and the guard reports "nothing unsaved" while writes sit in
MCP. Reproduced live at UTC+2 — `since=13:02Z` → server echo `15:02:00` → `total_changes=0`;
the same query at `11:02Z` → echo `13:02:00` → 2 changes.

The SessionStart hook already writes true UTC (`new Date().toISOString()`). A file whose
model-written fields are local is therefore internally inconsistent: two bases, one suffix.

**Legacy `events_log[*].ts`:** entries written before this rule carry local time with a `Z`.
No *correctness* guard reads them; their one consumer is the `<N>h ago` rendering in the
Output-discipline rule (SKILL.md), which for a legacy entry can therefore be off by the UTC
offset. They were deliberately left untouched, because rewriting ~30 lines of a live state
file is real risk against a cosmetic gain. Entries from this rule onward are UTC. Do not
"fix" them in bulk; they age out via pruning.

**Detector:** the hook warns when `last_save` or `last_reconciliation` lies in the future
relative to real UTC. That is exactly the window in which this defect bites the clear-cycle
(a save less than `UTC_OFFSET` hours before the resume). It warns only — it never guesses an
offset and rewrites, because a genuinely skewed clock is indistinguishable from a mislabel.

### v2 → v3 additive fields

| Field | Type | Default | Owner | Notes |
|---|---|---|---|---|
| `schema_version` | int | `3` | mxSave Step 4b.3 | bumped commit-style after 4b.1+4b.2 succeed |
| `last_pruned` | ISO 8601 OR null | `null` | mxSave Step 4b.3 + `orchestrate-reconcile.js` | `null` = never pruned. Stamped whenever the SessionStart hook caps `events_log` (last 10 `synced=true`, all `synced=false` kept) or mxSave Step 4b.3 runs. |
| `adhoc_tasks[*].status` | string OR null | `null` | mxOrchestrate Mode 3 + caller | structured token (prefix ∈ `{fixed,done,archived,later,active,in-progress}` + opt `-<suffix>`); used by mxSave Step 4b.1 for migration triage |
| `context_cleared_at` | ISO 8601 OR absent | absent | SessionStart hook (`orchestrate-reconcile.js`) writes, mxOrchestrate Init deletes | Set when SessionStart fires with `source ∈ {startup, clear, compact}` — the model has no prior conversation. `source=resume` does NOT set it. Init reads it as the PRIMARY staleness signal and deletes it after `mx_session_start`. The `age`-based check is only the fallback for hooks that predate this field. |
| `context_cleared_source` | string OR absent | absent | same as above | The raw `source` value, kept for diagnosis. |
| `context_cleared_session` | string OR absent | absent | same as above | The `session_id` of the session whose context was reset. `orchestrate-status.js` emits the RESUME directive only to that session (absent = any session, the behaviour before this key existed), so a second session starting in the same project no longer re-triggers RESUME in the first. |

The hook-only file `.claude/orchestrate-hook-seen.json` (written by `orchestrate-status.js`, never by a skill) keeps `no_workflow_sessions`: a map `session_id -> timestamp`, pruned to the 10 newest, marking which sessions already got the full NO_WORKFLOW directive. The older single key `no_workflow_session` is still read as a fallback.
| `last_schema_repair` | ISO 8601 OR absent | absent | SessionStart hook | When the hook last normalized fields. ⚡ Deliberately NOT `last_reconciliation`: JS hooks cannot reach MCP, so they must not stamp a field that asserts an MCP reconciliation happened. |
| `subagent_ran_since_save` | bool OR absent | absent | SubagentStop hook (`orchestrate-subagent-flag.js`) sets, mxSave Step 4a deletes | Boolean, NOT a counter — the hook cannot know whether the subagent wrote to MCP (Explore agents only read). Consumers (mxSave Final Block, mxOrchestrate Mode 5/6) treat `true` like `deltas >= 1` and verify the real magnitude via `mx_session_delta`. Clear: only mxSave removes it (Step 4a, Re-stamp mode). |
| `last_save_summary` | string OR absent | absent | mxSave Step 4b | Max 200 chars; read by `orchestrate-status.js` for the status summary line. |
| `last_save_session_note_doc_id` | int OR null | `null` | mxSave Step 4b | Session-note doc of the last save; read by `orchestrate-reconcile.js` (handoff note match) and Mode 5 enrichment (empty stack). |
| `last_save_session_id` | int OR absent | absent | mxSave Step 4b | Session that wrote `last_save_session_note_doc_id`. Re-stamp routing compares it with `session_id`; absent → full save. |

### Migration

Skills running with v2-aware-only code IGNORE the new fields. mxSave Step 4b.3 silently bumps `schema_version` and stamps `last_pruned` on the next /mxSave after upgrade. No backup file. No migration marker.

## Field `last_save_deltas` (Compact-Cycle, the single-writer rule)

- Pre-reset snapshot of the `state_deltas` value captured directly before the reset in mxSave Step 4
- Default `0` if the field is missing (legacy state files are backward-compatible)
- **Writers:** only mxSave — Step 4 AND the mxSave re-stamp mode (`last_save_deltas += state_deltas`)
- Consumers: mxSave Final Block (multi-stage threshold logic), `orchestrate-reconcile.js` at SessionStart (re-brief last-save line; PostCompact is not installed). **Note (corrected):** mxOrchestrate Mode 5/6/Auto-Invoke output emits a deltas-band line based on the LIVE counter `state_deltas` (deltas since last save reset), NOT on the pre-reset snapshot `last_save_deltas`. `last_save_deltas` is informational-only outside mxSave; mxOrchestrate increments `state_deltas` (step-done etc.) but never writes `last_save_deltas` (single-writer rule, SSoT).

## Stack rules

- `workflow_stack[0]` = active workflow
- park = set stack[0].status='parked' in place; a newly started WF is pushed to [0] (the parked one moves to index 1+)
- resume without ID = stack[0] parked → reactivate it; otherwise bring stack[1] to [0]
- resume = bring WF to [0] (LIFO or by ID)
- ⚡ Max 5 stack entries. >3 parked → warning "N parked WFs — recommend completing?"
- `state_deltas++`: on every step-done, ad-hoc, park, resume, start
- `events_log`: log every event immediately `{ts, type, wf, detail}`
- ⚡ **`events_log[*].detail` content rule:** detail MUST be a FACTUAL fragment that survives cross-session re-read without propagating hallucinations.
  - **Forbidden in `detail`:** relative temporal natural language — `gestern`, `heute`, `vorhin`, `yesterday`, `today`, `earlier`, `just now`, `soon`, `recently`. Any subagent reading the state file on the next call will echo the adverb as if it were ground truth (live-reproduced in a sibling project).
  - **Allowed in `detail`:** doc_ids (e.g. `doc#12`), WF-IDs (e.g. `WF-2026-04-15-007`), step summaries (e.g. `Step 2 → done, 8 AC + 4 OQ`), ISO-8601 timestamps when a past time must be referenced (e.g. `completed at 2026-04-15T17:24:38`).
  - **Recommended template:** `<action>: <what> (doc#<id>, WF=<wf-id>, <count>=<N>)`. Examples: `step_done: spec created (doc#12, WF=WF-2026-04-15-007, AC=8)`, `start: new-feature FR#12 (template=new-feature, doc#13)`.
  - **Reader protocol:** any downstream skill reading `events_log[*].detail` MUST treat the field as audit-log only — recompute temporal relations from `events_log[*].ts` (ISO-8601 UTC per the Timestamp base rule above), never parse adverbs out of `detail`.

## State operations (internal)

- `loadState()`: Read + parse file. Corrupt/missing → return empty state + warning.
- `saveState(state)`: JSON.stringify → write file.
- `addEvent(type, wf, detail)`: Push event to `events_log` + `state_deltas++`. `ts` = `date -u +%Y-%m-%dT%H:%M:%SZ` (Timestamp base rule).
