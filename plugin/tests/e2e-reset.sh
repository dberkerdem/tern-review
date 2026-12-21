#!/usr/bin/env bash
# Closes every pane of the isolated window except the first terminal, and
# resets the repo and review (keeps the running daemon and window).
set -euo pipefail
E2E="${E2E:-/tmp/trv-e2e}"
for v in $(env | grep '^TERN_' | cut -d= -f1); do unset "$v"; done
unset TRV_DATA
export TERN_CONFIG_DIR="$E2E/tern"
for pane in $(tern ls --json 2>/dev/null | jq -r '.sessions[].tabs[].blocks[].id' | sort -n | tail -n +2); do
  tern close "$pane" >/dev/null 2>&1 || true
done
"$(dirname "$0")/e2e-setup.sh" --keep-daemon
