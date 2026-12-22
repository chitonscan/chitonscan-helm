#!/usr/bin/env bash
# Helpers the install test shares. Nothing here waits with sleep alone: each wait polls a condition with a time limit,
# and a failure prints what the step was waiting for.
set -euo pipefail

NS=chitonscan
REL=cs
FULL=cs-chitonscan
export NS REL FULL

step() { printf '\n==> %s\n' "$*"; }
fail() {
	printf 'FAIL: %s\n' "$*" >&2
	exit 1
}
k() { kubectl --namespace "$NS" "$@"; }

# until_ok SECONDS WHAT COMMAND...: run COMMAND every two seconds until it succeeds, or fail after SECONDS.
until_ok() {
	local limit=$1 what=$2 end
	shift 2
	end=$((SECONDS + limit))
	until "$@" >/dev/null 2>&1; do
		[ "$SECONDS" -lt "$end" ] || fail "timed out after ${limit}s waiting for: $what"
		sleep 2
	done
}
