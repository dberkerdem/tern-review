# Lists are ordered and pageable

**Rule**: Every list has an explicit `ORDER BY` and optional `--limit` / `--cursor`; there is no default limit.

**Why**: Unordered output is flaky; silent truncation hides data.

**Enforced by**: `thread_list_filters` in `tests/behavior`.
