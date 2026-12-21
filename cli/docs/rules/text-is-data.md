# Outside text is data

**Rule**: Comments, replies and file content are never a shell word, a path or a flag.

**Why**: Review text is written by others and may be hostile.

**Enforced by**: Review checklist; argv-only runner; `scripts/check-rules.sh` bans shell invocations.
