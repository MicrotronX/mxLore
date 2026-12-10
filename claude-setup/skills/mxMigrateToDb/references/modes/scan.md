# Scan Mode (--scan)

Checks local docs/ against DB and detects stubs. No import, report only.

1. **Find non-migrated files:**
   - Per-doc_type loop `mx_search(project, doc_type=<dt>, limit=50)` (see `references/mx_search-pagination.md`; a single call is capped at 50 → if a type hits 50, warn AND for each candidate of that doc_type run `mx_search(project, query=<import title>, doc_type=<dt>, limit=5)` and match on normalized title, per SKILL.md "Import title" + 50-cap fail-safe) → build `existing_keys` set of `(doc_type, normalized title)`
   - List all *.md in docs/ (recursive, except index.md, status.md, CLAUDE.md)
   - Per file: Check the file's import title against `existing_keys`. !mx_search per file
   - No match = not migrated → include in report
2. **Stub detection in DB:**
   - Reuse the per-doc_type result set from step 1 (same 50-cap warning)
   - For each doc: Check token estimate from mx_search response
   - Docs with token_estimate < 50 = stub → include in report
3. **Output report:**
   ```
   ## Auto-Scan Report

   ### Non-migrated local files
   | File | doc_type (estimated) |
   |------|----------------------|
   | docs/plans/PLAN-foo.md | plan |

   ### Stub documents in DB (<50 tokens)
   | doc_id | Title | doc_type | Tokens |
   |--------|-------|----------|--------|
   | 360 | PLAN: Stub | plan | 12 |

   ### Recommendation
   - X files not migrated → run `/mxMigrateToDb`
   - Y stubs in DB → fill in or delete
   ```
4. **Do not make any changes** — report only
