# No prompts

**Rule**: No prompts and no TTY needs. Destructive commands name their target and support `--dry-run`.

**Why**: Agents and the plugin run `trv` without a terminal; a prompt hangs them.

**Enforced by**: `scripts/check-rules.sh` bans prompt crates in `Cargo.lock`; `--dry-run` tests in `tests/behavior`.
