# CLAUDE.md mx-rules Merge Logic

Used by Phase 5c and `--update-rules` mode. Source file: `/tmp/mxLore-skills-CLAUDE.md` (staged in Phase 2 via `install-skills.sh`).

Three branches based on state of `~/.claude/CLAUDE.md`:

## Branch 1 — File does not exist
Copy `/tmp/mxLore-skills-CLAUDE.md` verbatim to `~/.claude/CLAUDE.md`. New file contains the full mx-rules block inside markers.

## Branch 2 — File exists, mx-rules marker present
File already has both markers. The start marker may carry a version stamp, so match it as the regex `<!-- mx-rules-start( v[^ ]*)? -->` (e.g. `<!-- mx-rules-start v2026-09-24 -->` or the unversioned form); the end marker is `<!-- mx-rules-end -->`:
```
<!-- mx-rules-start v2026-09-24 -->
...old content...
<!-- mx-rules-end -->
```
Replace the whole old block, start line through end line inclusive, with the template's block (its start line included). The version stamp therefore becomes the template's, so the block no longer reads as outdated. User text above and below the block is preserved byte-for-byte.

⚡ Only touch the start..end block. Never edit user additions outside it. Never append a second block when a versioned start marker is present.

## Branch 3 — File exists, no markers
User has a CLAUDE.md without our marker block. Append the full mx-rules block (including both markers) at the end of the file, separated from existing content by a single blank line. Do not modify existing content.

## Cleanup
After merge (any branch): `rm /tmp/mxLore-skills-CLAUDE.md`.

## Edge cases
- Only one marker present (unbalanced, versioned or not) → treat as Branch 3 (append), warn user the old marker was not removed.
- Marker order reversed (`end` before `start`) → treat as Branch 3, warn.
- File is a symlink → follow the link, merge into the target.
