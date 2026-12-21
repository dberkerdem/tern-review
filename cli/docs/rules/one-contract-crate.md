# One contract crate

**Rule**: `trv-contract` holds exit codes, error kinds, payloads, enums and the settings catalog. No raw exit numbers or `std::process::exit` elsewhere (only `trv-cli/src/main.rs`).

**Why**: One source of truth keeps the schema, the docs and the code from drifting.

**Enforced by**: Clippy `disallowed-methods` (`clippy.toml`) and `scripts/check-rules.sh`.
