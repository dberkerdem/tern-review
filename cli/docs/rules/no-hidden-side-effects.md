# No hidden side effects

**Rule**: A command does what its name says and nothing else. Opening an older database migrates it forward; nothing else cleans up or migrates on the side.

**Why**: Surprising writes break trust and make bugs hard to find.

**Enforced by**: Review checklist; `reads_never_write` in `tests/behavior`.
