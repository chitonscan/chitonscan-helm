#!/usr/bin/env bash
# The install test: a kind cluster, the three stores the chart does not install, the certificates as Secrets, the chart
# installed, every role ready, an upload moved to a volume, and one upgrade. Run from the repository's root, after the images are built:
#   ci/install/run.sh NODE_IMAGE
# Needs docker, kind, kubectl, helm, openssl. The images ci.local/{chitond,inspector,mirror}:ci exist in the local
# docker, the clamav image is pulled by the cluster.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"
# shellcheck source=scan.sh
. "$here/scan.sh"
# shellcheck source=autoscaling.sh
. "$here/autoscaling.sh"
# shellcheck source=copy.sh
. "$here/copy.sh"

node_image=${1:?usage: run.sh NODE_IMAGE}
keda_version=${KEDA_VERSION:?KEDA_VERSION is the KEDA chart version}
keda_sha=${KEDA_SHA256:?KEDA_SHA256 is the sha256 of that chart}
cluster=chitonscan-install
work=$(mktemp -d)
seed=${SEED_DIR:-$work/seed}
chart=$root/charts/chitonscan
helm_values=(-f "$root/ci/values.yaml" -f "$here/values.yaml")
release_labels="app.kubernetes.io/name=chitonscan,app.kubernetes.io/instance=$REL"
busybox=docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
started=$SECONDS

# What a failed run leaves to read: the state of every pod, and the logs of those not ready.
diagnose() {
	printf '\n==== state at the failure ====\n'
	kubectl get pods,jobs,pvc -A -o wide 2>&1 || true
	printf '\n---- how each container last ended ----\n'
	kubectl get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{range .status.initContainerStatuses[*]}  {.name}: restarts {.restartCount}, last {.lastState.terminated.reason} exit {.lastState.terminated.exitCode}{"\n"}{end}{range .status.containerStatuses[*]}  {.name}: restarts {.restartCount}, last {.lastState.terminated.reason} exit {.lastState.terminated.exitCode}{"\n"}{end}{end}' 2>&1 || true
	printf '\n---- the mirror'"'"'s logs ----\n'
	kubectl -n "$NS" logs -l "app.kubernetes.io/component=mirror" --all-containers --tail=40 2>&1 || true
	printf '\n---- the roles'"'"' logs ----\n'
	for role in ingress web worker copy; do
		printf '\n-- %s --\n' "$role"
		kubectl -n "$NS" logs -l "app.kubernetes.io/component=$role" --all-containers --tail=30 2>&1 || true
	done
	printf '\n---- KEDA ----\n'
	kubectl get scaledobject,hpa -A 2>&1 || true
	kubectl -n "$NS" describe scaledobject 2>&1 | tail -60 || true
	kubectl -n keda logs -l app.kubernetes.io/name=keda-operator --tail=40 2>&1 || true
	for ns in "$NS" deps; do
		for p in $(kubectl -n "$ns" get pods -o name 2>/dev/null); do
			if ! kubectl -n "$ns" get "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True; then
				printf '\n---- %s/%s ----\n' "$ns" "$p"
				kubectl -n "$ns" describe "$p" 2>&1 | tail -40 || true
				kubectl -n "$ns" logs "$p" --all-containers --tail=40 2>&1 || true
				kubectl -n "$ns" logs "$p" --all-containers --previous --tail=20 2>&1 || true
			fi
		done
	done
}
cleanup() {
	code=$?
	forward_stop
	[ "$code" -eq 0 ] || diagnose
	kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
	rm -rf "$work"
	printf '\nelapsed %ss\n' "$((SECONDS - started))"
}
trap cleanup EXIT

step "the cluster ($node_image)"
kind create cluster --name "$cluster" --image "$node_image" --config "$here/kind.yaml" --wait 120s
for i in chitond inspector mirror; do kind load docker-image "ci.local/$i:ci" --name "$cluster"; done
kubectl wait node --all --for=condition=Ready --timeout=120s

step 'PostgreSQL, Valkey and S3, none of them encrypted'
pg_admin=$(openssl rand -hex 16)
vk_pass=$(openssl rand -hex 16)
kubectl create ns deps --dry-run=client -o yaml | kubectl label --local -f - pod-security.kubernetes.io/enforce=baseline -o yaml | kubectl apply -f -
kubectl -n deps create secret generic postgres-admin --from-literal=password="$pg_admin"
kubectl -n deps create secret generic valkey-password --from-literal=password="$vk_pass"
kubectl apply -f "$here/deps.yaml"
for d in postgres valkey s3; do kubectl -n deps rollout status "deploy/$d" --timeout=300s; done
# The bucket, made as the S3 service's own identity does it.
kubectl -n deps apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata: {name: make-bucket}
spec:
  backoffLimit: 20
  template:
    spec:
      restartPolicy: OnFailure
      containers:
        - name: aws
          image: docker.io/amazon/aws-cli@sha256:ac9e777bb646806860458cb4f10d89301e3208f3c0e8d44dc20fc47af12d0835
          args: [--endpoint-url, "http://s3.deps.svc:8333", s3api, create-bucket, --bucket, chitonscan]
          env:
            - {name: AWS_ACCESS_KEY_ID, value: chitonscan}
            - {name: AWS_SECRET_ACCESS_KEY, value: chitonscan-test-secret}
            - {name: AWS_DEFAULT_REGION, value: us-east-1}
YAML
kubectl -n deps wait job/make-bucket --for=condition=Complete --timeout=300s

step "the release's namespace and Secrets"
kubectl create ns "$NS"
kubectl label ns "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest
pg_url() { printf 'postgres://%s:%s@postgres.deps.svc:5432/chitonscan?sslmode=disable' "$1" "$2"; }
for r in ingress worker web migrate; do
	k create secret generic "db-$r" --from-literal=url="$(pg_url "chitond_$r" "$(openssl rand -hex 16)")"
done
k create secret generic db-admin \
	--from-literal=url="postgres://postgres:$pg_admin@postgres.deps.svc:5432/postgres?sslmode=disable"
for r in ingress worker web; do k create secret generic "vk-$r" --from-literal=password="$vk_pass"; done
k create secret generic encryption --from-literal=keys="1:$(head -c 32 /dev/urandom | base64)"
k create secret generic s3 --from-literal=credentials='{"accessKey":"chitonscan","secretKey":"chitonscan-test-secret"}'
k create secret generic storage-keys --from-literal=keys='{"accessKey":"chitonscan","secretKey":"chitonscan-test-secret"}'
make_copy_volume

# One certificate authority made here, and a certificate from it for each role, each kept as a Secret with the
# authority's certificate as ca.crt: what an operator with any issuer ends with.
step 'the certificates, made with openssl'
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=ci-ca \
	-keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
for r in ingress web worker mirror; do
	svc=$FULL-$r
	san="DNS:$svc,DNS:$svc.$NS,DNS:$svc.$NS.svc,DNS:$svc.$NS.svc.cluster.local"
	openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj "/CN=$svc" \
		-keyout "$work/$r.key" -out "$work/$r.csr" 2>/dev/null
	openssl x509 -req -in "$work/$r.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial -days 2 \
		-extfile <(printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth,clientAuth\n' "$san") \
		-out "$work/$r.crt" 2>/dev/null
	k create secret generic "tls-$r" --from-file=tls.crt="$work/$r.crt" --from-file=tls.key="$work/$r.key" \
		--from-file=ca.crt="$work/ca.crt"
done

step "KEDA $keda_version"
install_keda "$keda_version" "$keda_sha"

# The database and its four login roles, made by the application's own command, run by the operator (here, a Pod).
step 'the database, made with chitond setup database'
k apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: setup-database}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: chitond
      image: ci.local/chitond:ci
      imagePullPolicy: IfNotPresent
      args: [setup, database, --admin-url-file, /s/admin/url, --migrate-url-file, /s/migrate/url,
        --ingress-url-file, /s/ingress/url, --worker-url-file, /s/worker/url, --web-url-file, /s/web/url]
      securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
      volumeMounts:
$(for r in admin migrate ingress worker web; do printf '        - {name: %s, mountPath: /s/%s, readOnly: true}\n' "$r" "$r"; done)
  volumes:
$(for r in admin migrate ingress worker web; do printf '    - {name: %s, secret: {secretName: db-%s}}\n' "$r" "$r"; done)
YAML
setup_done() { [ "$(k get pod setup-database -o jsonpath='{.status.phase}')" = Succeeded ]; }
until_ok 120 'the database is set up' setup_done
k delete pod setup-database --wait=true

step 'install; a Secret an earlier attempt left keeps its password'
# A retried install finds the initial-admin Secret that the failed attempt made, which the account was made with. The
# chart must keep its password when it makes the Secret again.
retry_password=$(openssl rand -hex 16)
k create secret generic "$REL-initial-admin" --from-literal=password="$retry_password"
helm install "$REL" "$chart" --namespace "$NS" "${helm_values[@]}" --timeout 10m
admin_uid=$(k get secret "$REL-initial-admin" -o jsonpath='{.metadata.uid}')
admin_sum=$(k get secret "$REL-initial-admin" -o jsonpath='{.data.password}' | sha256sum)
[ -n "$admin_uid" ] || fail 'no initial-admin Secret'
[ "$(k get secret "$REL-initial-admin" -o jsonpath='{.data.password}' | base64 -d)" = "$retry_password" ] ||
	fail 'a retried install made the initial-admin password again'

# The signatures the workers use are put on the mirror's volume from here; no step waits for the mirror's own update.
# On a miss, the mirror image fetches them as it does in the cluster: `cvd update` is what mirror-update runs, once and
# into the seed directory, which the workflow caches.
# seeded: the three databases are in the seed directory.
seeded() {
	for db in main daily bytecode; do [ -s "$seed/db/$db.cvd" ] || return 1; done
}
step "the mirror's volume is filled from the test"
mkdir -p "$seed/db" "$seed/log"
if ! seeded; then
	docker run --rm --cpus=2 --user "$(id -u):$(id -g)" --read-only --cap-drop ALL --security-opt no-new-privileges \
		--tmpfs /tmp -v "$seed":/data --entrypoint sh ci.local/mirror:ci -c '
			[ -f /data/config.json ] || cvd config set --config /data/config.json --dbdir /data/db --logdir /data/log || exit 1
			cvd update --config /data/config.json'
fi
seeded || fail 'the mirror image fetched no databases'
# The mirror's own update starts with its pod and writes the same files, so the copy is made with the mirror stopped.
# The copy is the whole directory the mirror image made, state included, so the mirror finds nothing to fetch when it
# starts again.
k scale "deploy/$FULL-mirror" --replicas=0
mirror_stopped() { [ -z "$(k get pod -l "$release_labels,app.kubernetes.io/component=mirror" -o name)" ]; }
until_ok 180 "the mirror's pod is gone" mirror_stopped
k apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: seed}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  securityContext: {runAsNonRoot: true, runAsUser: 65532, runAsGroup: 65532, fsGroup: 65532, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: $busybox
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      volumeMounts: [{name: data, mountPath: /data}]
  volumes: [{name: data, persistentVolumeClaim: {claimName: $FULL-mirror}}]
YAML
k wait pod/seed --for=condition=Ready --timeout=300s
tar -C "$seed" -cf - config.json state.json db log | k exec -i seed -- tar -C /data -xf -
# The copy must be what was made: a file that differs is named here, not found later by the workers' signature checks.
sums() { sha256sum main.cvd daily.cvd bytecode.cvd; }
want=$(cd "$seed/db" && sums)
got=$(k exec seed -- sh -c 'cd /data/db && sha256sum main.cvd daily.cvd bytecode.cvd')
[ "$got" = "$want" ] || fail "the databases on the mirror's volume differ from the seed
want:
$want
got:
$got"
k delete pod seed --wait=true
k scale "deploy/$FULL-mirror" --replicas=1

# workers_ready: both worker pods are Ready. until_ok runs it again on each poll.
workers_ready() {
	[ "$(k get pod -l "$release_labels,app.kubernetes.io/component=worker" \
		-o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -cx True)" -eq 2 ]
}
# ready: every Deployment has all its replicas ready.
ready() {
	for d in ingress web mirror; do k rollout status "deploy/$FULL-$d" --timeout=600s; done
	until_ok 900 'both workers ready' workers_ready
}
step 'every role is ready'
ready

step 'a scan through the release'
scan_through_release

step 'autoscaling'
autoscaling_checks

step 'a move to a volume, through the copy worker'
move_to_volume

step 'upgrade; every role is ready again and the initial-admin Secret is unchanged'
helm upgrade "$REL" "$chart" --namespace "$NS" "${helm_values[@]}" --set podAnnotations.ci/upgrade=yes --timeout 10m
ready
replicas_stay
[ "$(k get secret "$REL-initial-admin" -o jsonpath='{.metadata.uid}')" = "$admin_uid" ] || fail 'the initial-admin Secret was made again'
[ "$(k get secret "$REL-initial-admin" -o jsonpath='{.data.password}' | sha256sum)" = "$admin_sum" ] || fail 'the initial-admin password changed'

echo
echo 'the install test passed'
