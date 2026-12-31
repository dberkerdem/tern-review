# Sourced by run.sh's env file and by a scenario's shell pane: checks that
# poll (no fixed sleeps) and print PASS-42 once they hold, for `expect`.

# poll COMMAND...: passes as soon as it succeeds, within 5 s.
poll() {
  clear
  local _
  for _ in $(seq 100); do
    if "$@" >/dev/null 2>&1; then
      echo "PASS-42"
      return
    fi
    sleep 0.05
  done
  echo "FAILED: $*"
  "$@"
}
_holds() {
  local filter="$1"
  shift
  trv --as reviewer "$@" | jq -e "$filter"
}
# want 'JQ FILTER' TRV ARGS...: the filter holds for trv's answer.
want() { poll _holds "$@"; }
# Hold just the watcher between spawn and folder registration.
hold_watch() {
  mkfifo "$TRV_DATA/start"
  mv ../bin/trv ../bin/trv-real
  cat >../bin/trv <<'SH'
#!/bin/sh
if [ "$4" = watch ]; then
  mv -f "$0-real" "$0"
  read -r go < "$TRV_DATA/start"
  exec "$0" "$@"
fi
exec "$0-real" "$@"
SH
  chmod +x ../bin/trv
}
# The pids of this run's `trv watch` processes, and no others.
watchers() {
  for p in $(pgrep -f 'trv --json --as reviewer watch'); do
    ps eww -p "$p" | grep -q "TRV_DATA=$TRV_DATA" && echo "$p"
  done
}
# The plugin's `trv watch` is up, or gone.
watching() { [ -n "$(watchers)" ]; }
unwatched() { ! watching; }
