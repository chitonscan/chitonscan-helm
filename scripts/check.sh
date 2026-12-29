#!/usr/bin/env bash
# The chart's checks: lint, a render for the oldest and the newest Kubernetes it supports checked against their
# schemas, the example network policies checked the same way, the refusals a missing or wrong value must give, and what
# the render must and must not contain. Needs helm and docker.
set -euo pipefail
cd "$(dirname "$0")/.."
chart=charts/chitonscan
values=ci/values.yaml
example=docs/examples/networkpolicy.yaml
# kubeconform, pinned by digest.
kubeconform=ghcr.io/yannh/kubeconform@sha256:faffaf43f95aa6425306e1ab8d6fcad72acb9049158f38e574c085ea1ec0f64e
# The CRD schemas, from a commit of the catalogue, not its main branch.
crds='https://raw.githubusercontent.com/datreeio/CRDs-catalog/6e41066928e40c53fca051e347546547ec96bb43/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

helm lint "$chart" -f "$values" --strict

# renderall ARGS...: the whole chart, rendered with the check values.
renderall() { helm template r "$chart" -f "$values" --namespace ns "$@"; }

# Everything the chart can render: the pod-deletion cost, the autoscaling and the pods' labels and annotations.
all_on=(--set podDeletionCost.enabled=true --set podAnnotations.a=b --set podLabels.l=m --set autoscaling.enabled=true)

for v in 1.30.0 1.34.0; do
  echo "render for Kubernetes $v"
  renderall --kube-version "$v" "${all_on[@]}" |
    docker run --rm -i "$kubeconform" -strict -summary -kubernetes-version "$v" \
      -schema-location default -schema-location "$crds" -
  echo "the example network policies for Kubernetes $v"
  docker run --rm -i "$kubeconform" -strict -summary -kubernetes-version "$v" -schema-location default - <"$example"
done

# refuses NAME ARGS...: helm template with ARGS must fail, naming WHAT.
fail=0
refuses() {
  local what=$1 name=$2
  shift 2
  if out=$(renderall "$@" 2>&1); then
    echo "NOT REFUSED: $name"
    fail=1
  elif ! grep -q -- "$what" <<<"$out"; then
    echo "REFUSED WITHOUT NAMING $what: $name"
    echo "$out" | head -5
    fail=1
  else
    echo "refused: $name"
  fi
}
refuses 'cluster_ranges' "no cluster ranges" --set 'config.net.cluster_ranges=null'
refuses 'valkey' "no Valkey address" --set 'config.valkey.address='
refuses 'public_url' "no public URL" --set 'config.web.public_url='
refuses 'images.clamav.repository' "no ClamAV image" --set 'images.clamav.repository='
refuses 'needs a tag or a digest' "no ClamAV tag or digest" --set 'images.clamav.tag='
refuses 'secrets.tls' "no ingress TLS Secret" --set 'secrets.tls.ingress='
refuses 'secrets.tls.mirror' "no mirror TLS Secret while the chart runs the mirror" --set 'secrets.tls.mirror='
refuses 'migrate' "no migrations Secret" --set 'secrets.database.migrate='
refuses 'encryption' "no encryption Secret" --set 'secrets.encryption='
refuses 'oidc' "an OIDC issuer without its Secret" --set 'config.oidc.issuer=https://idp.example.test'
refuses 'groups_claim' "administrator groups without a groups claim" --set 'config.oidc.admin_groups={ops}'
refuses "'nonsense' not allowed" "an unknown key" --set 'config.nonsense=1'
refuses "'nonsense' not allowed" "an unknown top-level key" --set 'nonsense=1'
refuses "'tls' not allowed" "an issuer, which the chart no longer takes" --set 'tls.issuerRef.name=issuer'
refuses 'rar_command' "a RAR command with no volume" --set 'config.archive.rar_command=/opt/rar/rar'
refuses 'rar_command' "a RAR command outside the mount" \
  --set 'config.archive.rar_command=/usr/bin/rar' --set 'rar.volume.emptyDir.sizeLimit=1Gi'
refuses 'below minReplicas' "an autoscaling maximum below its minimum" \
  --set autoscaling.enabled=true --set autoscaling.worker.minReplicas=5 --set autoscaling.worker.maxReplicas=3
refuses 'minReplicas' "an autoscaling minimum of none" --set autoscaling.worker.minReplicas=0
refuses "'nonsense' not allowed" "an unknown autoscaling key" --set 'autoscaling.nonsense=1'

# holds TEXT NEEDLE WHAT / lacks TEXT NEEDLE WHAT: a fixed string is, or is not, in the rendered TEXT.
holds() {
  if grep -qF -- "$2" <<<"$1"; then echo "contains: $3"; else echo "MISSING: $3"; fail=1; fi
}
lacks() {
  if grep -qF -- "$2" <<<"$1"; then echo "PRESENT: $3"; fail=1; else echo "absent: $3"; fi
}

# The worker pod.
worker=$(renderall --show-only templates/worker.yaml)
holds "$worker" 'main.c[vl]d' "clamd waits for main, as a .cvd or a .cld"
holds "$worker" 'daily.c[vl]d' "clamd waits for daily, as a .cvd or a .cld"
holds "$worker" 'until freshclam --config-file' "freshclam fetches until one succeeds before it runs as a daemon"
holds "$worker" '{name: CURL_CA_BUNDLE, value: /etc/mirror-ca/ca.crt}' "freshclam trusts the mirror's issuer"
holds "$worker" 'secretName: tls-mirror' "freshclam reads the ca.crt of the mirror's TLS Secret"
holds "$worker" '{name: TZ, value: UTC}' "clamd runs in UTC"
holds "$(renderall --show-only templates/configmap.yaml)" 'TestDatabases no' "freshclam does not load each new database to test it"
freshclam=$(awk '/^        - name: / { on = ($3 == "freshclam") } on' <<<"$worker")
holds "$freshclam" 'memory: 128Mi' "freshclam requests 128 MiB"
holds "$freshclam" 'memory: 384Mi' "freshclam may use 384 MiB"

# Stop: the grace period of each role is the design's table: ingress 300, worker 24 h and five minutes, web and the
# mirror the Kubernetes default.
grace() { # grace ROLE: the terminationGracePeriodSeconds of the role's Deployment, or nothing
  renderall | awk -v want="r-chitonscan-$1" '
    /^---$/ { if (name == want) print g; name = ""; g = ""; kind = ""; next }
    /^kind: / { kind = $2 }
    kind == "Deployment" && /^  name: / && name == "" { name = $2 }
    /terminationGracePeriodSeconds:/ { g = $2 }
    END { if (name == want) print g }'
}
# expect_grace ROLE WANT...: the role's grace period is one of WANT (an empty one is the default).
expect_grace() {
  local role=$1 got want
  shift
  got=$(grace "$role")
  for want in "$@"; do
    if [ "$got" = "$want" ]; then
      echo "contains: $role stops in '${got:-the default}'"
      return
    fi
  done
  echo "MISSING: $role stops in one of: $* (got '$got')"
  fail=1
}
expect_grace ingress 300
expect_grace worker 86700
expect_grace web '' 30
expect_grace mirror '' 30

# The pod-deletion cost: its token, its pod-name file and its Role are rendered when it is on, and not otherwise.
off=$(renderall)
on=$(renderall --set podDeletionCost.enabled=true)
holds "$on" '{path: pod-name, fieldRef: {fieldPath: metadata.name}}' "the worker's pod name is a file of the projected volume"
holds "$on" '{name: kube-token, mountPath: /var/run/secrets/kubernetes.io/serviceaccount, readOnly: true}' "the worker mounts its token"
holds "$on" 'verbs: [patch]' "the worker may patch pods, and nothing else"
lacks "$off" 'kube-token' "a token, with the pod-deletion cost off"
lacks "$off" 'kind: Role' "a Role, with the pod-deletion cost off"
lacks "$(renderall --set podDeletionCost.enabled=true --show-only templates/roles.yaml)" 'kube-token' "a token in ingress or web"
holds "$off" 'automountServiceAccountToken: false' "no token is mounted by default"

# replicas ROLE ARGS...: the replicas of the role's Deployment.
replicas() {
  local role=$1
  shift
  renderall "$@" | awk -v want="r-chitonscan-$role" '
    /^---$/ { if (name == want) print n; name = ""; n = ""; kind = ""; next }
    /^kind: / { kind = $2 }
    kind == "Deployment" && /^  name: / && name == "" { name = $2 }
    kind == "Deployment" && /^  replicas:/ { n = $2 }
    END { if (name == want) print n }'
}
# expect_replicas ROLE WANT ARGS...: the replicas of the role's Deployment.
expect_replicas() {
  local role=$1 want=$2 got
  shift 2
  got=$(replicas "$role" "$@")
  if [ "$got" = "$want" ]; then
    echo "contains: $role has '${got:-no}' replicas ($*)"
  else
    echo "MISSING: $role has '$want' replicas ($*), got '$got'"
    fail=1
  fi
}
expect_replicas worker 2
expect_replicas ingress 2
expect_replicas web 2
# With autoscaling on, KEDA owns the replicas: the three Deployments leave them out.
expect_replicas worker '' --set autoscaling.enabled=true
expect_replicas ingress '' --set autoscaling.enabled=true
expect_replicas web '' --set autoscaling.enabled=true

# Autoscaling: a ScaledObject for each of the workers, ingress and web with autoscaling on, and none otherwise.
lacks "$(renderall)" 'kind: ScaledObject' "a ScaledObject, with autoscaling off"
# scaled ROLE ARGS...: the role's ScaledObject, from the render with autoscaling on.
scaled() {
  local role=$1
  shift
  renderall --set autoscaling.enabled=true "$@" --show-only templates/autoscaling.yaml |
    awk -v want="name: r-chitonscan-$role" '/^---$/ { on = 0 } $0 == "  " want { on = 1 } on' |
    cat
}
status_url='url: "https://r-chitonscan-ingress.ns.svc:9090/status"'
worker=$(scaled worker)
holds "$worker" 'name: r-chitonscan-worker' "the workers have a ScaledObject"
holds "$worker" '    name: r-chitonscan-worker' "the workers' ScaledObject scales its own Deployment"
holds "$worker" "$status_url" "the workers read ingress's /status on port 9090 by the Service's name"
holds "$worker" 'valueLocation: demand' "the workers follow demand"
holds "$worker" 'targetValue: "1"' "the workers' target is 1 for each replica"
holds "$worker" 'stabilizationWindowSeconds: 300' "the workers scale down after 5 minutes"
holds "$worker" 'minReplicaCount: 2' "the workers' minimum is 2"
holds "$worker" 'maxReplicaCount: 20' "the workers' maximum is 20"
ingress=$(scaled ingress)
holds "$ingress" 'name: r-chitonscan-ingress' "ingress has a ScaledObject"
holds "$ingress" '    name: r-chitonscan-ingress' "ingress's ScaledObject scales its own Deployment"
holds "$ingress" "$status_url" "ingress reads its own /status on port 9090 by the Service's name"
holds "$ingress" 'valueLocation: requestsPerSecond' "ingress follows requestsPerSecond"
holds "$ingress" 'targetValue: "200"' "ingress's target is 200 for each replica"
lacks "$ingress" 'stabilizationWindowSeconds' "a scale-down window on ingress"
web=$(scaled web)
holds "$web" 'name: r-chitonscan-web' "web has a ScaledObject"
holds "$web" '    name: r-chitonscan-web' "web's ScaledObject scales its own Deployment"
holds "$web" 'type: cpu' "web follows its CPU"
holds "$web" 'value: "70"' "web's CPU target is 70%"
lacks "$web" 'metrics-api' "a metrics-api trigger on web"
holds "$(scaled worker --set autoscaling.worker.minReplicas=3 --set autoscaling.worker.maxReplicas=7)" 'minReplicaCount: 3' \
  "autoscaling.worker.minReplicas is the minimum"
holds "$(scaled worker --set autoscaling.worker.minReplicas=3 --set autoscaling.worker.maxReplicas=7)" 'maxReplicaCount: 7' \
  "autoscaling.worker.maxReplicas is the maximum"

# What the chart does not render, whatever its values.
everything=$(renderall "${all_on[@]}")
for kind in Certificate NetworkPolicy Ingress HTTPRoute ValidatingAdmissionPolicy ValidatingAdmissionPolicyBinding \
  ServiceMonitor PrometheusRule; do
  lacks "$everything" "kind: $kind" "an object of kind $kind"
done
lacks "$everything" 'name: r-chitonscan-setup' "a setup Job"
holds "$everything" 'name: r-initial-admin' "the initial-admin Secret"
holds "$everything" 'kind: Job' "the migrations Job"

# The pods' labels and annotations: on every pod template of the release (ingress, web, worker, the mirror and the
# migrations Job).
for want in 'l: m' 'a: b'; do
  got=$(grep -cxF -- "        $want" <<<"$everything" || true)
  if [ "$got" -eq 5 ]; then
    echo "contains: '$want' on all five pod templates"
  else
    echo "MISSING: '$want' on all five pod templates (found $got)"
    fail=1
  fi
done

# The copy worker: rendered only where the operator gives it volumes.
copy_on=(--set-json 'copy.extraVolumes=[{"name":"archive","persistentVolumeClaim":{"claimName":"archive"}}]'
  --set-json 'copy.extraVolumeMounts=[{"name":"archive","mountPath":"/srv/archive"}]')
lacks "$(renderall "${all_on[@]}")" 'app.kubernetes.io/component: copy' "a copy worker with no volumes"
# only TEMPLATE ARGS...: one template, rendered with the copy worker's volumes.
only() {
  local t=$1
  shift
  renderall "${copy_on[@]}" "$@" --show-only "templates/$t.yaml"
}
for v in 1.30.0 1.34.0; do
  echo "render with the copy worker for Kubernetes $v"
  renderall --kube-version "$v" "${all_on[@]}" "${copy_on[@]}" --set 'secrets.storage={keys-a,keys-b}' |
    docker run --rm -i "$kubeconform" -strict -summary -kubernetes-version "$v" \
      -schema-location default -schema-location "$crds" -
done
copy=$(only copy)
holds "$copy" 'name: r-chitonscan-copy' "the copy worker is rendered with copy.extraVolumes"
holds "$copy" '{name: CHITOND_ROLE, value: copy}' "it runs the copy role"
holds "$copy" 'type: Recreate' "its strategy is Recreate"
holds "$copy" 'claimName: archive' "it has the operator's volume"
holds "$copy" 'mountPath: /srv/archive' "it mounts the operator's volume"
holds "$copy" 'secretName: tls-worker' "it reads the worker's TLS Secret"
holds "$copy" 'secretName: db-worker' "it reads the worker's database Secret"
holds "$copy" 'secretName: vk-worker' "it reads the worker's Valkey Secret"
lacks "$copy" 'fsGroup' "an fsGroup on the copy worker, which would change the operator's files"
holds "$(only copy --set copy.podSecurityContext.fsGroup=70)" 'fsGroup: 70' "copy.podSecurityContext sets fsGroup"
holds "$(only copy --set-json 'copy.podSecurityContext.supplementalGroups=[71]')" '- 71' \
  "copy.podSecurityContext sets supplementalGroups"
holds "$(only copy --set copy.podSecurityContext.fsGroup=70)" 'runAsUser: 65532' "the rest of the security context stays"
got=$(renderall "${copy_on[@]}" | grep -c 'claimName: archive' || true)
if [ "$got" -eq 1 ]; then echo "contains: the copy volumes in one pod only"; else
  echo "MISSING: the copy volumes in one pod only (found $got)"; fail=1
fi
grace_copy=$(grep -F 'terminationGracePeriodSeconds:' <<<"$copy" | awk '{ print $2 }')
if [ "$grace_copy" = 86700 ]; then echo "contains: the copy worker stops in 86700"; else
  echo "MISSING: the copy worker stops in 86700 (got '$grace_copy')"; fail=1
fi
holds "$copy" '  replicas: 1' "the copy worker has one replica without autoscaling"
lacks "$(only copy --set autoscaling.enabled=true)" '  replicas:' "replicas on the copy worker, with autoscaling"
lacks "$copy" 'kind: Service' "a Service for the copy worker"
scaledcopy=$(only autoscaling --set autoscaling.enabled=true |
  awk '/^---$/ { on = 0 } $0 == "  name: r-chitonscan-copy" { on = 1 } on')
holds "$scaledcopy" 'minReplicaCount: 0' "the copy worker scales from none"
holds "$scaledcopy" 'maxReplicaCount: 1' "the copy worker scales to one at most"
holds "$scaledcopy" 'valueLocation: copies' "the copy worker follows copies"
lacks "$(renderall --set autoscaling.enabled=true)" 'valueLocation: copies' "a ScaledObject for a copy worker not rendered"

# The Secrets of storage credentials: in ingress, the workers and the copy worker, and in no other pod.
storage_on=(--set 'secrets.storage={keys-a,keys-b}')
for t in copy worker roles; do
  holds "$(only "$t" "${storage_on[@]}")" 'mountPath: /etc/chitond/storage' "$t mounts the storage credentials"
done
got=$(renderall "${copy_on[@]}" "${storage_on[@]}" | grep -c 'name: "keys-b"' || true)
if [ "$got" -eq 3 ]; then echo "contains: the storage Secrets in ingress, the worker and the copy worker alone"; else
  echo "MISSING: the storage Secrets in three pods (found $got)"; fail=1
fi
holds "$(renderall "${storage_on[@]}" --show-only templates/configmap.yaml)" 'credentials_dir: /etc/chitond/storage' \
  "the deployment file names the directory"
lacks "$(renderall)" 'credentials_dir' "storage.credentials_dir with no storage Secret"

# Storage: the chart creates none but the mirror's claim, and no Secret but the administrator's and the apply file's.
with_copy=$(renderall "${all_on[@]}" "${copy_on[@]}" "${storage_on[@]}")
got=$(grep -cx 'kind: PersistentVolumeClaim' <<<"$with_copy" || true)
if [ "$got" -eq 1 ]; then echo "contains: the mirror's claim alone"; else
  echo "MISSING: one PersistentVolumeClaim, the mirror's (found $got)"; fail=1
fi
got=$(grep -cx 'kind: Secret' <<<"$with_copy" || true)
want=$(grep -cx 'kind: Secret' <<<"$everything" || true)
if [ "$got" -eq "$want" ]; then echo "contains: no Secret more for the copy worker"; else
  echo "MISSING: no Secret more for the copy worker (found $got, want $want)"; fail=1
fi
refuses "'extraVolumes' not allowed" "worker.extraVolumes, which the copy worker replaces" \
  --set-json 'worker.extraVolumes=[]'
exit $fail
