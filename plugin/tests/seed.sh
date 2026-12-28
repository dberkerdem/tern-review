# Sourced by each scenario's env file: a fresh repo with a document review
# (rv_1) and a code review of `feature` (rv_2); the shell is left in the repo.

rm -rf "$TRV_DATA" repo
(
  set -e
  c() { git -c user.email=t@example.com -c user.name=t commit -qm "$@"; }
  git init -q -b main repo
  cd repo
  printf '# Design\n\nWe cache forever.\n\n- one\n- two\n\nSecond para with foo.\n' >design.md
  printf 'line one\r\nfoo bar\r\n' >crlf.md
  git add .
  c init
  trv review create --doc design.md
  trv --as reviewer thread add rv_1 --quote "cache forever" --severity blocking --body "Forever? What about invalidation?"
  trv thread add rv_1 --quote foo --body "agent note on foo"
  git checkout -qb feature
  printf 'fn a() {}\nfn b() {}\nfn c() {}\n' >lib.rs
  git add lib.rs
  c "add lib"
  printf 'fn a() {}\nfn b() { todo!() }\nfn c() {}\n' >lib.rs
  git add -u
  c "fill b"
  trv review create --base main --title "feature vs main"
  trv thread add rv_2 --sha "$(git rev-parse --short HEAD)" --file lib.rs --side new --lines 2-2 --severity blocking --body "todo! in b"
  git checkout -q main
) >/dev/null && cd repo
