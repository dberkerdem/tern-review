#!/usr/bin/env bash
# Checks the rules in docs/rules/ that no compiler or test enforces.
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0

# no-prompts: no interactive prompt crates.
if grep -E '^name = "(dialoguer|inquire|promptly|rustyline|requestty|cliclack|demand)"' Cargo.lock; then
  echo "check-rules: prompt crate in Cargo.lock (docs/rules/no-prompts.md)"; fail=1
fi

# one-exit: std::process::exit only in trv-cli/src/main.rs.
if grep -rn --include='*.rs' 'process::exit' crates | grep -v '^crates/trv-cli/src/main.rs:'; then
  echo "check-rules: process::exit outside trv-cli/src/main.rs (docs/rules/one-contract-crate.md)"; fail=1
fi

# argv-runner: external programs only through trv-core's runner.
if grep -rn --include='*.rs' 'Command::new' crates | grep -v '^crates/trv-core/src/exec.rs:' | grep -v '/tests/' | grep -v '#\[cfg(test)\]'; then
  echo "check-rules: Command::new outside trv-core/src/exec.rs (docs/rules/external-programs.md)"; fail=1
fi

# no shell: never run a shell.
if grep -rnE --include='*.rs' '"(sh|bash|cmd|cmd\.exe|powershell)"' crates/*/src; then
  echo "check-rules: shell invocation in source (docs/rules/text-is-data.md)"; fail=1
fi

exit $fail
