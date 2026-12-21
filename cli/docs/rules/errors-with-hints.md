# Errors carry kind, code and hint

**Rule**: Every error has a kind, an exit code and, when there is an obvious next step, a hint whose commands (in backticks) are real.

**Why**: The next step should be one copy away, for people and agents.

**Enforced by**: `hint_texts_in_source_are_real_commands` and `payloads_match_schema_and_hints_are_real` in `tests/contract`.
