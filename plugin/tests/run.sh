#!/usr/bin/env bash
# The plugin's end-to-end tests: `tern plugin test` plays tests/*.txt in a
# headless Tern, light and dark, against throwaway data and the workspace's
# `trv`. A plain `tern plugin test` cannot: the scenarios need a seeded repo
# (tests/seed.sh) and the plugin needs this `trv`, not the installed one.
#
#   tests/run.sh                 every scenario
#   tests/run.sh keys watcher    some of them
#   OUT=/tmp/shots tests/run.sh  keep the screenshots
set -euo pipefail
plugin="$(cd "$(dirname "$0")/.." && pwd)"
tern="${TERN:-tern}"
(cd "$plugin/../cli" && cargo build -q -p trv-cli)

t="$(cd "$(mktemp -d /tmp/trv-test.XXXXXX)" && pwd -P)"
export TRV_DATA="$t/data"

mkdir "$t/bin" "$t/data" "$t/home" "$t/scenarios"
cp "$plugin/tests/lib.sh" "$t/lib.sh"
cp "$plugin/tests/fake_agent.py" "$t/fake_agent.py"
cp "$plugin/tests/slow_trv.sh" "$t/slow_trv.sh"
ln -s "$plugin/../cli/target/debug/trv" "$t/bin/trv"
# What a scenario sources in its pane, which starts in $t with a clean environment.
{
  echo "export TRV_DATA=\"$t/data\" PATH=\"$t/bin:\$PATH\""
  echo ". \"$t/lib.sh\""
  echo ". \"$plugin/tests/seed.sh\""
} >"$t/env"
# Stands in for the login shell. Tern asks it for the PATH that plugins find
# `trv` on; this way your dotfiles and an installed `trv` stay out. It carries
# the real shell's name, which Tern's shell integration (`run`) goes by.
real="$(command -v zsh || command -v bash)"
shell="$t/home/${real##*/}"
cat >"$shell" <<SHELL
#!/bin/sh
if [ -n "\$TERN_ENV_CAPTURE" ]; then
  PATH="$t/bin:\$PATH"
  export PATH
  eval "\$4"
  exit
fi
exec "$real" "\$@"
SHELL
chmod +x "$shell"

# Scenarios name absolute paths the run cannot know as @T@ (the run folder).
paths=()
for name in "$@"; do paths+=("$plugin/tests/$name.txt"); done
[ "${#paths[@]}" -gt 0 ] || paths=("$plugin"/tests/*.txt)
scenarios=()
for file in "${paths[@]}"; do
  out="$t/scenarios/$(basename "$file")"
  sed "s#@T@#$t#g" "$file" >"$out"
  scenarios+=("$out")
done

. "$t/lib.sh"
cleanup() {
  local rc=$?
  kill $(watchers) 2>/dev/null || true
  if [ "$rc" = 0 ]; then rm -rf "$t"; else echo "kept for inspection: $t" >&2; fi
}
trap cleanup EXIT

# Anything Tern or an agent put in the environment points at your own session.
for v in $(compgen -e | grep -E '^(TERN_|PI_|OMP)' || true); do unset "$v"; done
cd "$t"
HOME="$t/home" SHELL="$shell" TERN_CONFIG_DIR="$t/home/config" STENCIL_LOG_DIR="$t" \
  "$tern" plugin test "$plugin" "${scenarios[@]}" --out "${OUT:-$t/out}"
