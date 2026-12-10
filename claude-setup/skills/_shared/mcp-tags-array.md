# MCP Tags Array — Canonical Rule (Shared)

Single source-of-truth for the `tags` parameter on MCP write tools
(`mx_create_doc`, `mx_add_tags`, `mx_remove_tags`). `mx_update_doc` has NO `tags` param (ignored) — use `mx_add_tags`/`mx_remove_tags`.

## Rule

`tags` MUST be a real JSON array, NOT a stringified JSON.

`mx_create_doc` (mx.Tool.Write.pas, HandleCreateDoc): check is
`if AParams.GetValue('tags') is TJSONArray`. A JSON string fails the type
check and tags are silently dropped (no error).
`mx_add_tags`/`mx_remove_tags` (mx.Tool.Write.Meta.pas): non-array raises
`Parameter "tags" must be a JSON array`; empty array raises `must not be empty`.

## Examples

Correct (array):

```json
{ "tags": ["health-finding", "warning"] }
```

Wrong (string — silently dropped):

```json
{ "tags": "[\"health-finding\", \"warning\"]" }
```

Wrong (comma-separated — silently dropped):

```json
{ "tags": "health-finding,warning" }
```

## Notes

- Tag length max 50 chars per item — see `_shared/mcp-clamp-limits.md`.
- Empty array `[]`: no-op on `mx_create_doc`; error on add/remove_tags. Tags are never cleared via `[]`.
- Verify `mx_create_doc` writes with `mx_detail` and inspect `tags` (silent drop). add/remove_tags report errors directly.
