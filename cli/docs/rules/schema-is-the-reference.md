# trv schema is the agent reference

**Rule**: `SKILL.md` teaches the workflow only and names no flags; agents read `trv schema` and command help.

**Why**: A skill that copies flags drifts from the binary.

**Enforced by**: `skill_names_no_flags` in `tests/contract`.
