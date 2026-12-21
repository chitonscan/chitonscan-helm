#!/usr/bin/env bash
# Helpers the install test's scripts share. Nothing here waits with sleep alone: each wait polls a condition with a
# time limit, and a failure prints what the step was waiting for.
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

# until SECONDS WHAT COMMAND...: run COMMAND every two seconds until it succeeds, or fail after SECONDS.
until_ok() {
	local limit=$1 what=$2 end
	shift 2
	end=$((SECONDS + limit))
	until "$@" >/dev/null 2>&1; do
		[ "$SECONDS" -lt "$end" ] || fail "timed out after ${limit}s waiting for: $what"
		sleep 2
	done
}

# A curl pod in a namespace, to reach what the release serves. The CA file is copied in once.
probe() {
	local ns=$1
	kubectl get ns "$ns" >/dev/null 2>&1 || kubectl create ns "$ns"
	kubectl --namespace "$ns" get pod probe >/dev/null 2>&1 && return 0
	kubectl --namespace "$ns" apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: probe}
spec:
  automountServiceAccountToken: false
  containers:
    - name: curl
      image: docker.io/curlimages/curl@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c
      command: [sleep, "3600"]
YAML
	kubectl --namespace "$ns" wait pod/probe --for=condition=Ready --timeout=120s
	kubectl --namespace "$ns" exec -i probe -- sh -c 'cat >/tmp/ca.crt' <"$CA_FILE"
}
