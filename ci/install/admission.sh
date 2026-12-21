#!/usr/bin/env bash
# Cases of the worker's admission policy, against the API server of the cluster. Each is a request made with a
# token of the worker's ServiceAccount, bound to a Pod of the namespace, as the kubelet's own token is. A refused case
# passes only with the policy's own message in the answer, so that a refusal by RBAC or by a schema cannot stand for it.
#   admission.sh
set -euo pipefail
here=$(dirname "$0")
# shellcheck source=lib.sh
. "$here/lib.sh"

SA=$FULL-worker
COST=controller.kubernetes.io/pod-deletion-cost
server=$(kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.server}')
cafile=$(mktemp)
kubectl config view --raw --minify -o jsonpath='{.clusters[0].cluster.certificate-authority-data}' | base64 -d >"$cafile"
pass=0

cleanup() { rm -f "$cafile" "$cafile.err"; }
trap cleanup EXIT

# as TOKEN ARGS...: kubectl as the holder of TOKEN, and as nobody else.
as() {
	local t=$1
	shift
	kubectl --kubeconfig=/dev/null --server "$server" --certificate-authority "$cafile" --token "$t" --namespace "$NS" "$@"
}
# token POD [SERVICEACCOUNT]: a token of the ServiceAccount bound to POD; with none, a token bound to nothing.
token() {
	if [ "${1:-}" = none ]; then
		k create token "${2:-$SA}" --duration 10m
	else
		k create token "${2:-$SA}" --duration 10m --bound-object-kind Pod --bound-object-name "$1" \
			--bound-object-uid "$(k get pod "$1" -o jsonpath='{.metadata.uid}')"
	fi
}

# allowed NAME POD TOKEN PATCH, refused NAME POD TOKEN PATCH MESSAGE
allowed() {
	local name=$1 target=$2 t=$3 patch=$4
	as "$t" patch pod "$target" --type merge -p "$patch" >/dev/null 2>"$cafile.err" ||
		fail "admission: $name: the request was refused: $(cat "$cafile.err")"
	printf 'ok   allowed  %s\n' "$name"
	pass=$((pass + 1))
}
refused() {
	local name=$1 target=$2 t=$3 patch=$4 msg=$5
	if as "$t" patch pod "$target" --type merge -p "$patch" >/dev/null 2>"$cafile.err"; then
		fail "admission: $name: the request was allowed"
	fi
	grep -qF -- "$msg" "$cafile.err" || fail "admission: $name: refused without the policy's message '$msg': $(cat "$cafile.err")"
	printf 'ok   refused  %s\n' "$name"
	pass=$((pass + 1))
}

step "admission policy: the cases, on a worker Pod and the web Pod"
worker=$(k get pod -l "app.kubernetes.io/instance=$REL,app.kubernetes.io/component=worker" -o jsonpath='{.items[0].metadata.name}')
web=$(k get pod -l "app.kubernetes.io/instance=$REL,app.kubernetes.io/component=web" -o jsonpath='{.items[0].metadata.name}')
own=$(token "$worker")
msg_own='the worker may change only its own Pod'
msg_ann="the worker may change only the annotation $COST"
msg_num='the pod-deletion cost is a whole number'
msg_owner='the worker may not change the owners of its Pod'
msg_fin='the worker may not change the finalizers of its Pod'
ann() { printf '{"metadata":{"annotations":{"%s":%s}}}' "$1" "$2"; }

allowed 'own pod, cost set' "$worker" "$own" "$(ann "$COST" '"0"')"
refused 'another pod' "$web" "$own" "$(ann "$COST" '"1"')" "$msg_own"
refused 'another annotation added' "$worker" "$own" "$(ann x '"1"')" "$msg_ann"
refused 'owner references changed' "$worker" "$own" \
	'{"metadata":{"ownerReferences":[{"apiVersion":"v1","kind":"ConfigMap","name":"x","uid":"00000000-0000-0000-0000-000000000001"}]}}' "$msg_owner"
refused 'finalizers added' "$worker" "$own" '{"metadata":{"finalizers":["example.com/other"]}}' "$msg_fin"
refused 'cost not a number' "$worker" "$own" "$(ann "$COST" '"12x"')" "$msg_num"

[ "$pass" -eq 6 ] || fail "admission: $pass cases ran, not 6"

step "admission policy: the worker's token reads nothing"
if as "$own" get pod "$worker" >/dev/null 2>"$cafile.err"; then fail "admission: the worker's token can get a Pod"; fi
grep -q 'forbidden' "$cafile.err" || fail "admission: get was not forbidden: $(cat "$cafile.err")"
echo "admission cases passed"
