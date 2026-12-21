#!/usr/bin/env bash
# Runs one scenario file against the isolated window from e2e-setup.sh.
# Lines are `tern ctl` scenario commands; `!` lines run in a shell with
# TRV_DATA set, and fail the scenario when they exit non-zero.
set -euo pipefail
E2E="${E2E:-/tmp/trv-e2e}"
here="$(cd "$(dirname "$0")/.." && pwd)"
for v in $(env | grep '^TERN_' | cut -d= -f1); do unset "$v"; done
export TERN_CONFIG_DIR="$E2E/tern" TRV_DATA="$E2E/tern/plugin-data/tern-review"
export TRV="$here/../cli/target/debug/trv"
scenario="$1"
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  case "$line" in
    ''|'#'*) continue ;;
    '!'*)
      if ! (cd "$E2E/repo" && bash -c "${line:1}"); then
        echo "FAIL $scenario:$n: $line" >&2
        exit 1
      fi
      ;;
    *)
      out=$(tern ctl --control "$E2E/ctl.sock" "$line" 2>&1 || true)
      if printf '%s' "$out" | grep -q '"ok":false'; then
        echo "FAIL $scenario:$n: $line -> $out" >&2
        exit 1
      fi
      ;;
  esac
done < "$scenario"
echo "ok $scenario"
