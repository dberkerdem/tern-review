#!/usr/bin/env bash
# Prepares an isolated Tern for the scenario tests: its own config dir
# (TERN_CONFIG_DIR), this plugin linked there, `trv` from the workspace, and a
# fresh repo with a document review. Start the daemon and window afterwards:
#
#   TERN_CONFIG_DIR=$E2E/tern tern daemon --socket $E2E/tern/daemon.sock
#   TERN_CONFIG_DIR=$E2E/tern tern --control $E2E/ctl.sock $E2E/repo
#
# Then run a scenario: tests/e2e-run.sh tests/scenarios/<name>.txt
set -euo pipefail
E2E="${E2E:-/tmp/trv-e2e}"
here="$(cd "$(dirname "$0")/.." && pwd)"
trv="$here/../cli/target/debug/trv"
[ -x "$trv" ] || (cd "$here/../cli" && cargo build -q -p trv-cli)

# Anything Tern put in the environment points at the user's own window.
for v in $(env | grep '^TERN_' | cut -d= -f1); do unset "$v"; done
export TERN_CONFIG_DIR="$E2E/tern"

[ "${1:-}" = "--keep-daemon" ] || pkill -f "daemon --socket $E2E/tern/daemon.sock" 2>/dev/null || true
rm -rf "$E2E/repo" "$E2E/tern/daemon.state" "$E2E/tern/panes" "$E2E/tern/plugin-data/tern-review/reviews.db"*
mkdir -p "$E2E/tern/plugin-data/tern-review"
printf '{"cli_path": "%s"}\n' "$trv" > "$E2E/tern/plugin-data/tern-review/kv.json"
tern plugin link "$here" >/dev/null

export TRV_DATA="$E2E/tern/plugin-data/tern-review"
git init -q -b main "$E2E/repo"
cd "$E2E/repo"
printf '# Design\n\nWe cache forever.\n\n- one\n- two\n\nSecond para with foo.\n' > design.md
printf 'line one\r\nfoo bar\r\n' > crlf.md
git add . && git -c user.email=t@example.com -c user.name=t commit -qm init
"$trv" review create --doc design.md >/dev/null
"$trv" --as reviewer thread add rv_1 --quote "cache forever" --severity blocking --body "Forever? What about invalidation?" >/dev/null
"$trv" thread add rv_1 --quote foo --body "agent note on foo" >/dev/null
git checkout -qb feature
printf 'fn a() {}\nfn b() {}\nfn c() {}\n' > lib.rs
git add lib.rs && git -c user.email=t@example.com -c user.name=t commit -qm "add lib"
printf 'fn a() {}\nfn b() { todo!() }\nfn c() {}\n' > lib.rs
git -c user.email=t@example.com -c user.name=t commit -qam "fill b"
"$trv" review create --base main --title "feature vs main" >/dev/null
"$trv" thread add rv_2 --sha "$(git rev-parse --short HEAD)" --file lib.rs --side new --lines 2-2 --severity blocking --body "todo! in b" >/dev/null
git checkout -q main
echo "$E2E ready: rv_1 at $E2E/repo/.tern-review/rv_1.review"
