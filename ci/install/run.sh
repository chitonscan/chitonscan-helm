#!/usr/bin/env bash
# The install test: a kind cluster, the dependencies the chart does not install, and the chart installed and upgraded
# with its network policies on. Run from the repository's root, after the images are built:
#   ci/install/run.sh NODE_IMAGE
# Needs docker, kind, kubectl, helm, curl, openssl, jq. The images ci.local/{chitond,inspector,mirror}:ci exist in
# the local docker, the clamav image is pulled by the cluster.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
# shellcheck source=lib.sh
. "$here/lib.sh"

node_image=${1:?usage: run.sh NODE_IMAGE}
cluster=chitonscan-install
work=$(mktemp -d)
CA_FILE=$work/ca.crt
export CA_FILE
seed=${SEED_DIR:-$work/seed}
chart=$root/charts/chitonscan
helm_values=(-f "$root/ci/values.yaml" -f "$here/values.yaml")
release_labels="app.kubernetes.io/name=chitonscan,app.kubernetes.io/instance=$REL"
busybox=docker.io/library/busybox@sha256:5b0da975d434fb4475a57a353c505122dffbe8b066b7414a3a4391e20bc41028
started=$SECONDS

# What a failed run leaves to read: the state of every pod, and the logs of those not ready.
diagnose() {
	printf '\n==== state at the failure ====\n'
	kubectl get pods,jobs,networkpolicy,certificate,pvc -A -o wide 2>&1 || true
	for ns in "$NS" deps cert-manager; do
		for p in $(kubectl -n "$ns" get pods -o name 2>/dev/null); do
			if ! kubectl -n "$ns" get "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -q True; then
				printf '\n---- %s/%s ----\n' "$ns" "$p"
				kubectl -n "$ns" describe "$p" 2>&1 | tail -40 || true
				kubectl -n "$ns" logs "$p" --all-containers --tail=40 2>&1 || true
			fi
		done
	done
}
cleanup() {
	code=$?
	[ "$code" -eq 0 ] || diagnose
	kind delete cluster --name "$cluster" >/dev/null 2>&1 || true
	rm -rf "$work"
	printf '\nelapsed %ss\n' "$((SECONDS - started))"
}
trap cleanup EXIT

# --- cluster -----------------------------------------------------------------------------------------------------
step "the cluster ($node_image)"
kind create cluster --name "$cluster" --image "$node_image" --config "$here/kind.yaml" --wait 120s
for i in chitond inspector mirror; do kind load docker-image "ci.local/$i:ci" --name "$cluster"; done
kubectl wait node --all --for=condition=Ready --timeout=120s

# The network policies must be enforced here, or the rest of the test proves nothing about them.
step "the network plugin enforces policies"
kubectl create ns np-probe
kubectl -n np-probe apply -f - <<YAML
apiVersion: v1
kind: Pod
metadata: {name: closed, labels: {app: closed}}
spec:
  containers: [{name: c, image: $busybox, command: [sh, -c, 'httpd -f -p 8080']}]
---
apiVersion: v1
kind: Pod
metadata: {name: open, labels: {app: open}}
spec:
  containers: [{name: c, image: $busybox, command: [sh, -c, 'httpd -f -p 8080']}]
---
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  containers: [{name: c, image: $busybox, command: [sleep, "3600"]}]
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny}
spec:
  podSelector: {matchLabels: {app: closed}}
  policyTypes: [Ingress]
YAML
kubectl -n np-probe wait pod --all --for=condition=Ready --timeout=120s
open_ip=$(kubectl -n np-probe get pod open -o jsonpath='{.status.podIP}')
closed_ip=$(kubectl -n np-probe get pod closed -o jsonpath='{.status.podIP}')
until_ok 60 'the open pod answers' kubectl -n np-probe exec client -- wget -q -T 3 -O /dev/null "http://$open_ip:8080/"
if kubectl -n np-probe exec client -- wget -q -T 3 -O /dev/null "http://$closed_ip:8080/" >/dev/null 2>&1; then
	fail 'the network plugin does not enforce NetworkPolicy: a pod a policy closes answered'
fi
kubectl delete ns np-probe --wait=false

# --- the certificate issuer --------------------------------------------------------------------------------------
step 'cert-manager and the test issuer'
cm_url=https://github.com/cert-manager/cert-manager/releases/download/v1.22.0/cert-manager.yaml
cm_sha=31988d40b809e2a07393c3fbcb954601bc262fb50e2c6bfb394f8acf57a348fd
curl -fsSL --retry 3 -o "$work/cert-manager.yaml" "$cm_url"
echo "$cm_sha  $work/cert-manager.yaml" | sha256sum -c -
kubectl apply -f "$work/cert-manager.yaml"
for d in cert-manager cert-manager-cainjector cert-manager-webhook; do
	kubectl -n cert-manager rollout status "deploy/$d" --timeout=180s
done
# The webhook can answer a little after its Deployment is ready: apply until it takes the issuers.
until_ok 120 'cert-manager takes the issuers' kubectl apply -f "$here/issuers.yaml"
kubectl -n cert-manager wait certificate/ci-ca --for=condition=Ready --timeout=120s
kubectl wait clusterissuer/ci-ca --for=condition=Ready --timeout=120s
kubectl -n cert-manager get secret ci-ca -o jsonpath='{.data.ca\.crt}' | base64 -d >"$CA_FILE"

# --- the dependencies --------------------------------------------------------------------------------------------
step 'PostgreSQL, Valkey and S3'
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

# --- the release's namespace and Secrets -------------------------------------------------------------------------
step "the release's namespace and Secrets"
kubectl create ns "$NS"
kubectl label ns "$NS" pod-security.kubernetes.io/enforce=restricted pod-security.kubernetes.io/enforce-version=latest
pg_url() { printf 'postgres://%s:%s@postgres.deps.svc:5432/chitonscan?sslmode=disable' "$1" "$2"; }
declare -A role_pw
for r in ingress worker web migrate; do
	role_pw[$r]=$(openssl rand -hex 16)
	k create secret generic "db-$r" --from-literal=url="$(pg_url "chitond_$r" "${role_pw[$r]}")"
done
for r in ingress worker web; do k create secret generic "vk-$r" --from-literal=password="$vk_pass"; done
k create secret generic encryption --from-literal=keys="1:$(head -c 32 /dev/urandom | base64)"
s3_creds='{"accessKey":"chitonscan","secretKey":"chitonscan-test-secret"}'
k create secret generic s3 --from-literal=credentials="$s3_creds"
k create secret generic s3-admin --from-literal=credentials="$s3_creds"
k create secret generic db-admin \
	--from-literal=url="postgres://postgres:$pg_admin@postgres.deps.svc:5432/postgres?sslmode=disable"

# The API server as a pod reaches it: the address behind the kubernetes Service.
api_ip=$(kubectl get endpoints kubernetes -n default -o jsonpath='{.subsets[0].addresses[0].ip}')
api_port=$(kubectl get endpoints kubernetes -n default -o jsonpath='{.subsets[0].ports[0].port}')
[ -n "$api_ip" ] && [ -n "$api_port" ] || fail 'no address for the API server'
phase() { # phase NAME BUCKET_JOB_ENABLED: what differs between the install and the upgrade
	cat >"$work/$1.yaml" <<YAML
networkPolicy:
  kubeAPI: {peers: [{ipBlock: {cidr: $api_ip/32}}], port: $api_port}
setup:
  database: {enabled: true}
  bucket: {enabled: $2}
YAML
}
phase install false
phase upgrade true

# --- install: policies on, the database Job enabled -----------------------------------------------------------------------
step 'install, with the policies on and the database Job enabled'
helm install "$REL" "$chart" --namespace "$NS" "${helm_values[@]}" -f "$work/install.yaml" --timeout 10m
admin_uid=$(k get secret "$REL-initial-admin" -o jsonpath='{.metadata.uid}')
admin_sum=$(k get secret "$REL-initial-admin" -o jsonpath='{.data.password}' | sha256sum)
[ -n "$admin_uid" ] || fail 'no initial-admin Secret'

# --- the signatures the workers use are put on the mirror's volume; no step waits for the mirror's own update ---------
step 'the mirror volume is filled from the test'
mkdir -p "$seed"
for db in main daily bytecode; do
	[ -s "$seed/$db.cvd" ] ||
		curl -fsSL --retry 5 --retry-delay 10 -A 'ClamAV/1.5 (OS: linux-gnu)' -o "$seed/$db.cvd" "https://database.clamav.net/$db.cvd"
done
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
k exec seed -- mkdir -p /data/db
for db in main daily bytecode; do k exec -i seed -- sh -c "cat >/data/db/$db.cvd" <"$seed/$db.cvd"; done
k delete pod seed --wait=true

step 'every role is ready'
for d in ingress web mirror; do k rollout status "deploy/$FULL-$d" --timeout=600s; done
until_ok 900 'both workers ready' test "$(k get pod -l "$release_labels,app.kubernetes.io/component=worker" \
	-o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | grep -cx True)" -eq 2

# --- the checks ---------------------------------------------------------------------------------------------------
step '/status answers over TLS, from one pod'
probe monitoring
ingress_ip=$(k get pod -l "$release_labels,app.kubernetes.io/component=ingress" -o jsonpath='{.items[0].status.podIP}')
kubectl -n monitoring exec probe -- curl -fsS --cacert /tmp/ca.crt \
	--resolve "$FULL-ingress.$NS.svc:9090:$ingress_ip" "https://$FULL-ingress.$NS.svc:9090/status" >/dev/null ||
	fail 'ingress: /status did not answer over TLS'

step "each worker's pod-deletion cost is 0 on its own Pod, and no write failed"
for p in $(k get pod -l "$release_labels,app.kubernetes.io/component=worker" -o name); do
	until_ok 120 "$p has the cost annotation 0" test "$(k get "$p" -o jsonpath='{.metadata.annotations.controller\.kubernetes\.io/pod-deletion-cost}')" = 0
	ip=$(k get "$p" -o jsonpath='{.status.podIP}')
	m=$(kubectl -n monitoring exec probe -- curl -fsS --cacert /tmp/ca.crt \
		--resolve "$FULL-worker.$NS.svc:9090:$ip" "https://$FULL-worker.$NS.svc:9090/metrics")
	if grep -E 'pod_deletion_cost_writes_total\{[^}]*result="failed"' <<<"$m" | grep -Evq ' 0$'; then fail "$p: a cost write failed"; fi
done

step 'the admission policy, against the API server'
"$here/admission.sh"

# --- upgrade: the bucket Job, behind the default deny ---------------------------------------------------------------
step 'upgrade that enables the bucket Job; the initial-admin Secret is unchanged'
k get networkpolicy "$FULL-default-deny" >/dev/null || fail 'there is no default deny to run the Job behind'
helm upgrade "$REL" "$chart" --namespace "$NS" "${helm_values[@]}" -f "$work/upgrade.yaml" --timeout 10m
[ "$(k get secret "$REL-initial-admin" -o jsonpath='{.metadata.uid}')" = "$admin_uid" ] || fail 'the initial-admin Secret was made again'
[ "$(k get secret "$REL-initial-admin" -o jsonpath='{.data.password}' | sha256sum)" = "$admin_sum" ] || fail 'the initial-admin password changed'

echo
echo 'the install test passed'
