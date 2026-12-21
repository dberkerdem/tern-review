# Schema is generated

**Rule**: `trv schema` is built from the clap tree and `trv-contract`, never written by hand.

**Why**: A hand-written reference goes stale; a generated one cannot.

**Enforced by**: `payloads_match_schema_and_hints_are_real` in `tests/contract`.
