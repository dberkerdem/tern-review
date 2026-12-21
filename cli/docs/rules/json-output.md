# JSON for programs, text for people

**Rule**: Output is JSON when stdout is not a terminal; `--json` and `--text` force one.

**Why**: Programs need stable payloads; people need readable lines.

**Enforced by**: `piped_output_is_json_and_text_flag_gives_text` in `tests/contract`.
