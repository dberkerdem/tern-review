#!/usr/bin/env bash
# Writes tests/migration/fixtures/v<N>.db: a database made by this trv with
# one doc review, threads, a sent round and a reply. Run once per schema version.
set -euo pipefail
cd "$(dirname "$0")/.."
cargo build -q -p trv-cli
trv="$PWD/target/debug/trv"
version="${1:?usage: make-fixture.sh <schema version>}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export TRV_DATA="$work/data" TRV_TEST_NOW_MS=1800000000000
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
git init -q -b main "$work/repo"
cd "$work/repo"
printf '# Doc\n\nfoo bar\n' > a.md
git add a.md && git commit -qm init
"$trv" review create --doc a.md >/dev/null
"$trv" --as reviewer thread add rv_1 --quote foo --severity blocking --body "why foo" >/dev/null
"$trv" --as reviewer round send rv_1 >/dev/null
"$trv" thread reply rv_1 c1 --outcome fixed --body "changed" >/dev/null
"$trv" --as reviewer viewed set rv_1 --file a.md >/dev/null
cd - >/dev/null
cp "$work/data/reviews.db" "tests/migration/fixtures/v$version.db"
echo "wrote tests/migration/fixtures/v$version.db"
