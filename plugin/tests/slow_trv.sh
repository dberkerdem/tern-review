#!/bin/sh
for arg in "$@"; do
	if [ "$arg" = "path" ]; then
		sleep 11
		break
	fi
done
exec "$(dirname "$0")/trv-real" "$@"
