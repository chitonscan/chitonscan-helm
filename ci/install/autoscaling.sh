#!/usr/bin/env bash
# The autoscaling part of the install test: KEDA is installed from a chart whose checksum is checked, and once the release
# runs, its four ScaledObjects are Ready, their HPAs exist, KEDA has read the workers', ingress's and the copy worker's
# figures from ingress's /status over TLS, and the figures are in /status as the code reports them. Sourced by run.sh after scan.sh;
# it uses its helpers, and $work, $token and $here.

# shellcheck disable=SC2154 # $work, $here and $token are run.sh's and scan.sh's

# install_keda VERSION SHA256: the chart of that KEDA release, from its repository, checked against SHA256 before it is used;
# the operator is given the test's certificate authority (keda-values.yaml). The images are the chart's, by tag.
install_keda() {
	local version=$1 sha=$2
	curl -fsSL --retry 3 -o "$work/keda.tgz" "https://kedacore.github.io/charts/keda-$version.tgz"
	echo "$sha  $work/keda.tgz" | sha256sum -c - || fail "the KEDA $version chart is not the one pinned"
	kubectl create ns keda
	kubectl -n keda create secret generic ci-ca --from-file=ca.crt="$work/ca.crt"
	helm install keda "$work/keda.tgz" --namespace keda -f "$here/keda-values.yaml" --wait --timeout 5m
}

# scaledobject_ready ROLE: the role's ScaledObject is Ready.
scaledobject_ready() {
	[ "$(k get scaledobject "$FULL-$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]
}
scaledobjects_ready() {
	scaledobject_ready worker && scaledobject_ready ingress && scaledobject_ready web && scaledobject_ready copy
}

# keda_value ROLE: KEDA's reading of the role's figure, as the external metrics API gives it, left in $reading.
keda_value() {
	local metric
	metric=$(k get scaledobject "$FULL-$1" -o jsonpath='{.status.externalMetricNames[0]}')
	[ -n "$metric" ] || return 1
	reading=$(kubectl get --raw "/apis/external.metrics.k8s.io/v1beta1/namespaces/$NS/$metric?labelSelector=scaledobject.keda.sh%2Fname%3D$FULL-$1" |
		jq -r '.items[0].value // empty')
	[[ $reading =~ ^[0-9]+(\.[0-9]+)?m?$ ]]
}
worker_read() { keda_value worker; }
ingress_read() { keda_value ingress; }
copy_read() { keda_value copy; }

# status_numbers: ingress's own /status, through the port-forward to its ops port, has all the figures as numbers.
status_call() {
	curl -sS --max-time 20 --cacert "$work/ca.crt" \
		--connect-to "$FULL-ingress.$NS.svc:9090:127.0.0.1:$ops_port" "https://$FULL-ingress.$NS.svc:9090/status"
}
status_numbers() {
	status_call | jq -e '[.queue.waiting, .queue.running, .queue.oldestWaitSeconds, .demand, .copies, .requestsPerSecond] | all(type == "number")' \
		>/dev/null
}
# traffic_seen: some requests have been counted: a clean file is sent to ingress, and /status reports a rate above zero.
traffic_seen() {
	ingress_call -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/octet-stream' \
		--data-binary "@$work/clean.txt" "$(ingress_url '/v1/scans?name=traffic.txt')" >/dev/null
	status_call | jq -e '.requestsPerSecond > 0' >/dev/null
}

# autoscaling_checks: needs scan_through_release to have run, for the token and the clean file.
autoscaling_checks() {
	ops_port=18090
	forward_start
	kubectl -n "$NS" port-forward "svc/$FULL-ingress" "$ops_port:9090" >"$work/forward-ops.log" 2>&1 &
	forwards+=($!)
	until_ok 60 'ingress answers on its ops port through its port-forward' status_numbers
	step 'the four ScaledObjects are Ready, with an HPA each'
	until_ok 300 'the ScaledObjects are Ready' scaledobjects_ready
	for r in worker ingress web copy; do
		k get hpa "keda-hpa-$FULL-$r" >/dev/null || fail "no HPA for the $r ScaledObject"
	done
	step "ingress's /status has the figures, and counts the requests"
	until_ok 60 'a request rate above zero in ingress /status' traffic_seen
	step "KEDA reads the workers', ingress's and the copy worker's figures from /status over TLS"
	until_ok 180 "KEDA reads the workers' demand" worker_read
	printf 'KEDA reads demand %s\n' "$reading"
	until_ok 180 "KEDA reads ingress's requestsPerSecond" ingress_read
	printf 'KEDA reads requestsPerSecond %s\n' "$reading"
	until_ok 180 "KEDA reads the copy worker's copies" copy_read
	printf 'KEDA reads copies %s\n' "$reading"
	forward_stop
}

# replicas_stay: a helm upgrade, which leaves the replicas out, has not reset the workers to the default of one.
replicas_stay() {
	[ "$(k get deploy "$FULL-worker" -o jsonpath='{.spec.replicas}')" = 2 ] || fail 'the upgrade changed the workers'"'"' replicas'
}
