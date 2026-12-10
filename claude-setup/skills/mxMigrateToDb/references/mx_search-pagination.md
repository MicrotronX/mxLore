# mx_search Pagination Constraint

⚡ **mx_search has NO server-side pagination** — there is no `offset` parameter (silently ignored), and `limit` is hard-capped at 50 by the server (`mx.Tool.Read.pas`, mx_search handler: `if MaxLimit > 50 then MaxLimit := 50`). A single call is the only option per filter.

⚡ **Coverage warning:** if the project has >50 docs, a single call CANNOT see them all. Use `doc_type` filtering to narrow the scope (e.g. one call per `doc_type='plan'`, `doc_type='spec'`, `doc_type='decision'` etc.) and merge the results.

Doc types to iterate: plan, spec, decision, status, workflow_log, session_note, finding, reference, snippet, note, bugreport, feature_request, todo, assumption, lesson.

If a per-type query hits 50 docs: cleanup aborts; import checks each candidate of that doc_type via `mx_search(query=<import title>, doc_type=<dt>, limit=5)` (title match) instead of trusting the inventory (`mx_batch_create` inserts duplicates). Import title = see SKILL.md "Import title".

## Per-doc_type loop pattern

```
all_docs = []
for dt in [plan, spec, decision, session_note, workflow_log, reference, note, bugreport, feature_request, todo, assumption, lesson, finding, snippet, status]:
  page = mx_search(project='<slug>', doc_type=dt, limit=50)
  if len(page) >= 50: mark_capped(dt)  # import: per-candidate title search; cleanup: abort
  all_docs.extend(page)
```

Build set from `all_docs`: `existing_keys: set of (doc_type, normalized title)` (lowercase; mx_search rows have no slug field). Use this set for ALL duplicate checks. !individual mx_search per file.

## Cleanup hard fail-safe

If any single per-doc_type call returns exactly 50 results during cleanup, abort cleanup with an explicit error — the inventory is incomplete and cleanup is unsafe (silent data loss risk: deletable files whose DB match lives in the un-fetched tail would be kept as "not in DB" and mis-reported). The user must wait for server-side pagination support.
