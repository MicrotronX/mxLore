---
name: mxHealth
description: Use when the user says "/health", "/mxHealth", "health check", "check knowledge db", "verify consistency", "db health", or otherwise wants to verify Knowledge-DB and docs/ consistency via MCP. Runs 15 consistency checks (document metadata, cross-references, orphaned relations, status consistency, CLAUDE.md weight, local/DB sync, AI-Steno format, skill-evolution metrics, AI-Batch status, backlog hygiene) and persists findings via Skill Evolution. Loop-capable. ⚡ MCP-required — aborts if Knowledge-DB is unreachable.
allowed-tools: Read, Write, Edit, Grep, Glob, Bash
context: fork
agent: general-purpose
model: sonnet
effort: medium
background: false
---

# /mxHealth — Knowledge-DB Consistency Checker (AI-Steno: !=forbidden →=use ⚡=critical ?=ask)

> **Context:** runs forked (frontmatter `context: fork`) — the harness gives it its own context; the caller gets only the report. Called via the Agent tool instead → same rules. !main-context. Result: max 20 lines, problems only.

Health-Check-Agent. Verify consistency of Knowledge-DB + local docs/.

## Trigger phrases

This skill fires on:
- `/health`, `/mxHealth`
- Natural language: "health check", "check knowledge db", "verify consistency", "db health", "audit the project state"
- Programmatic: pre-release validation, periodic `/loop` invocation, pre-commit integrity sweep

## MCP Required
⚡ mxHealth is MCP-dependent by design. Phases P1-P15 all query the Knowledge-DB. If `mx_ping` fails in Init step 2 → print `"MCP unreachable — /mxHealth requires MCP."` and ABORT. No partial runs, no local-only fallback mode. The caller should retry once MCP is back.

## Init
1. CLAUDE.md→`**Slug:**`=project. ∅slug→?user (forked run → report "no slug" + abort; the caller asks)
2. ⚡ tools deferred? → load first per `~/.claude/skills/_shared/mcp-tools-load.md` (tool-missing ≠ server-down; ABORT only on a real ping error). mx_ping()→OK=continue | Error→"MCP unreachable — /mxHealth requires MCP." ABORT

## Phase 1: Load Inventory
Execute in parallel:
1. `mx_briefing(project)` — Overview
2. `mx_search(project, doc_type=<one type>, include_content=false, limit=50)` — ONE call per doc_type (plan, spec, decision, workflow_log, + types P4/P9 need). ⚡ server clamps limit to 50 + has no offset → call returning 50 rows = `truncated` (mark in report). Coverage `N/total` per type (total from briefing counts)
3. Glob local: `docs/reference/*.md`
4. Read CLAUDE.md + docs/status.md
5. Count: DB-Docs total, local reference files, CLAUDE.md bytes (`wc -c`) + longest line (`LC_ALL=C awk`, budget per P7)

## Phase 2: 15 Checks

Per-check details (trigger, what is checked, severity, persistence target) →
`Read ~/.claude/skills/mxHealth/references/checks.md.`

| #   | Check                          | Severity         |
|-----|--------------------------------|------------------|
| P1  | Document Metadata (DB)         | ERROR/WARNING    |
| P2  | Format Consistency (sample)    | INFO             |
| P3  | Cross-Reference Consistency    | ERROR/WARNING    |
| P4  | Status Consistency (PLAN/ADR/BR/FR/note) | WARNING |
| P5  | Workflow Consistency           | WARNING          |
| P6  | Local/DB Sync                  | WARNING/INFO     |
| P7  | CLAUDE.md + Reference          | ERROR/WARNING/INFO |
| P8  | Orphaned Local Files           | INFO             |
| P9  | Content Depth (token<50)       | WARNING          |
| P10 | Auto-Relations Scan            | INFO             |
| P11 | CLAUDE.md Duplicate Check      | WARNING          |
| P12 | AI-Steno Format Check          | WARNING          |
| P13 | Skill Evolution Metrics        | WARNING/INFO     |
| P14 | AI-Batch Status                | INFO             |
| P15 | Backlog Hygiene (read-only)    | WARNING/INFO     |

ERROR vs WARNING is binding: ERROR = invariant violation (must fix); WARNING
= drift/risk (should fix); INFO = advisory (no persistence).

## Phase 3: Report

```markdown
## /mxHealth Report — YYYY-MM-DD HH:MM
**Project:** <slug> | **Scope:** <all|decisions|plans|specs|workflows>

### DB Inventory
| doc_type | Count |
|----------|-------|

### Findings
| # | Severity | Check | Finding | Document |
|---|----------|-------|---------|----------|

### Summary
X ERROR | Y WARNING | Z INFO | Checked: N DB docs, M local files
```
∅problems→`/mxHealth: All checks passed. DB+docs/ consistent.`

### Phase 3b: Persist Findings→MCP Notes
⚡ **Read-path gate first:** `Read ~/.claude/skills/_shared/skill-metrics-gate.md` (SSoT). Findings from **gated** rules (per-rule results already computed in P13, 0 extra MCP calls)→inline only, skip Note here AND exclude from Phase 4 bugreport. `record_finding` (below) still runs for them.
For each remaining finding with severity ERROR or WARNING:
1. Deduplication: mx_search(project, doc_type='note', query='[Health] <title>', limit=1)
   - Match with same title→skip
2. mx_create_doc(project, doc_type='note', title='[Health] <finding-title>', content='Severity: <sev>\n<details>\nFound: YYYY-MM-DD', tags=["health-finding","<severity-tag>"])
   - ERROR→tag 'bug', WARNING→tag 'improvement'
3. Output: `Auto-Notes: N created, M skipped (duplicate)`
∅findings or INFO only→skip

## Phase 4: Auto-Bugreport + Persist Findings (ERROR/WARNING)
**Project routing:** Store findings in the target project, NOT blanket in the mx-infrastructure project.
- Skill/Setup/Tool findings (affect mx* infrastructure)→`project='mxLore'`
- Project-specific findings (stubs, local docs, missing relations)→`project=<target-project>`
`mx_create_doc(project=<see routing>, doc_type='bugreport', title='mxHealth: findings <project-slug>', tags=["mxhealth-auto"], status='reported')` — stable title, counts→content !title
Deduplication: mx_search(project, query='mxHealth: findings <slug>', tag='mxhealth-auto', doc_type='bugreport', status='reported') before creating → hit→mx_update_doc !new doc. ∅ERROR/WARNING→no report.
⚡ Gated-rule findings (Phase 3b gate, `_shared/skill-metrics-gate.md`) are excluded — all findings gated→no bugreport at all.

⚡ Tags param contract (Phase 3b + Phase 4): `Read ~/.claude/skills/_shared/mcp-tags-array.md.`

**Skill Evolution:** For each finding (ERROR+WARNING): `mx_skill_manage(action='record_finding', skill='mxHealth', rule_id='<pN-lowercase>' (e.g. p1-metadata, p3-crossref, p4-status), project='<slug>', severity='<error|warning>', title='<finding summary>', details='<document + finding>')`
- context_hash='<check>:<doc_id>' for dedup across runs
- ∅MCP→skip (already captured in bugreport)
- ⚡ **Record the verdict too.** Read `~/.claude/skills/_shared/skill-verdicts.md` (SSoT). Recording a finding without ever recording the user's call leaves it `pending` forever, and `precision` for that rule stays `0/0` — the server renders that as `0.0`, indistinguishable from "always wrong". Fixed→`confirmed` | user declines→`dismissed` | user says the check misread→`false_positive` | user never ruled→`pending` (report it, !dismiss it). Forked run → record pending only; report ends with `uids: …` line for the caller.

## Phase 5: P9 Stub List (report-only)
List P9 doc_ids (`doc_id | doc_type | title | token_estimate`) → caller decides. !delete !archive !modify. ∅P9→skip.

## Loop Mode (--loop or /loop context)
- Compact output: only `mxHealth: X ERROR Y WARNING Z INFO` + findings one-liners
- !report header !inventory table !summary block
- !prompts, !interactive steps
- Bugreport only on ERROR (WARNING→skip in loop), dedup by stable title (!run-varying numbers/counts/dates in title)
- ⚡ Phase 3b WARNING notes are NOT created in loop runs (only ERROR bugreports). WARNING findings are STILL recorded via `mx_skill_manage record_finding` (no notes) so their finding_uid enters the known-uid set and they are not reprinted each iteration.
- ∅findings→single line: `mxHealth OK — 0 problems`

⚡ **Delta semantics:** forked run = no memory of prior iterations → read step first: `mx_skill_findings_list(skill='mxHealth', project=<slug>, limit=200)` (single call, ALL statuses — pending+confirmed+dismissed+false_positive; !page param; 200 rows back→mark run `truncated`) → collect known `finding_uid` set (response has no `context_hash`; uid = `mxHealth:<rule_id>:<context_hash>`). Each iteration fires P1-P15 fresh; finding is "new" if its uid (`mxHealth:<rule_id>:<check>:<doc_id>`) is NOT in that set. Matching uid → suppress output line.
⚡ **INFO findings in loop mode:** suppress entirely from output (Phase 4 persists only ERROR+WARNING, so INFOs would re-print every iteration).

## Rules
- Read-only + bug notes (Phase 3b/4) + P9 list report-only. !modify document contents
- MCP error→ERROR in report, !abort
- >20 docs/type→sampling(max 10 via mx_batch_detail). P1 on all(from mx_search). ⚡ !individual mx_detail calls→always mx_batch_detail(doc_ids=[...], level='full')
- IP protection: metadata+structure only. UTF-8 without BOM. !assumptions→facts only
- ⚡ **VARCHAR clamps for persisted findings:** `Read ~/.claude/skills/_shared/mcp-clamp-limits.md.` `rule_id` max 100 chars (pN-kebab-case slugs are short, safe), `file_path` max 500 chars, `details` is TEXT (unclamped but keep focused).
- ⚡ **Severity mapping** (report → MCP): `ERROR` → `error`, `WARNING` → `warning`, `INFO` → `info`. Canonical lowercase on the wire.
- ⚡ **Self-check recursion guard:** if mxHealth runs on a project slug named `mxHealth` (none exists), skip Phase 3b/4 persistence. Self-review findings are reported inline only.
- ⚡ **Mirror sync:** only when editing this skill's files: `Read ~/.claude/skills/_shared/mirror-sync.md.`
