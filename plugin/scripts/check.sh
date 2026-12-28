#!/usr/bin/env bash
# Type-checks the plugin with luau-lsp against Tern's definitions, then runs
# the unit tests of lib/ under plain luau when it is installed.
set -euo pipefail
cd "$(dirname "$0")/.."
tern plugin types . >/dev/null
# The plugin still needs the old solver, even with Tern 1.0.3's typed awaitables.
luau-lsp analyze --platform=standard --flag LuauSolverV2=false \
  --definitions=@tern=tern.d.luau --ignore='tests/**' \
  host.luau window.luau lib/*.luau
if command -v luau >/dev/null; then
  luau tests/model_test.luau
  luau tests/comment_test.luau
else
  echo "check: luau not installed; unit tests skipped" >&2
fi
