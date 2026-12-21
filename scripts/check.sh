#!/usr/bin/env bash
# The chart's checks: lint, a render for the oldest and the newest Kubernetes it supports checked against their
# schemas, and the refusals a missing or wrong value must give. Needs helm and docker.
set -euo pipefail
cd "$(dirname "$0")/.."
chart=charts/chitonscan
values=ci/values.yaml
# kubeconform, pinned by digest.
kubeconform=ghcr.io/yannh/kubeconform@sha256:faffaf43f95aa6425306e1ab8d6fcad72acb9049158f38e574c085ea1ec0f64e
# The CRD schemas, from a commit of the catalogue, not its main branch.
crds='https://raw.githubusercontent.com/datreeio/CRDs-catalog/6e41066928e40c53fca051e347546547ec96bb43/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

helm lint "$chart" -f "$values" --strict

# Everything the chart can render: both routing objects, and addresses and ranges in net.allow.
all_on=(--set routing.httpRoute.enabled=true --set 'routing.httpRoute.parentRefs[0].name=gw'
  --set routing.ingress.enabled=true --set 'config.net.allow={198.51.100.0/24,2001:db8::1}'
  --set setup.database.enabled=true --set setup.database.adminSecret=db-admin
  --set setup.bucket.enabled=true --set setup.bucket.adminSecret=s3-admin)

for v in 1.30.0 1.34.0; do
  echo "render for Kubernetes $v"
  helm template r "$chart" -f "$values" --namespace ns --kube-version "$v" "${all_on[@]}" |
    docker run --rm -i "$kubeconform" -strict -summary -kubernetes-version "$v" \
      -schema-location default -schema-location "$crds" -
done

# refuses NAME ARGS...: helm template with ARGS must fail, naming WHAT.
fail=0
refuses() {
  local what=$1 name=$2
  shift 2
  if out=$(helm template r "$chart" -f "$values" --namespace ns "$@" 2>&1); then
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
refuses 'issuerRef' "no issuer" --set 'tls.issuerRef.name='
refuses 'migrate' "no migrations Secret" --set 'secrets.database.migrate='
refuses 'encryption' "no encryption Secret" --set 'secrets.encryption='
refuses 'oidc' "an OIDC issuer without its Secret" --set 'config.oidc.issuer=https://idp.example.test'
refuses "'nonsense' not allowed" "an unknown key" --set 'config.nonsense=1'
refuses "'nonsense' not allowed" "an unknown top-level key" --set 'nonsense=1'
refuses 'networkPolicy.gateway.peers' "no gateway peers" --set 'networkPolicy.gateway.peers=null'
refuses 'networkPolicy.postgres.peers' "no PostgreSQL peers" --set 'networkPolicy.postgres.peers=null'
refuses 'networkPolicy.valkey.peers' "no Valkey peers" --set 'networkPolicy.valkey.peers=null'
refuses 'networkPolicy.s3.peers' "no S3 peers" --set 'networkPolicy.s3.peers=null'
refuses 'networkPolicy.kubeAPI.peers' "no API server peers" --set 'networkPolicy.kubeAPI.peers=null'
refuses 'host.example.test' "a host name in net.allow while the policies are on" \
  --set 'config.net.allow={host.example.test}'
refuses 'setup.database.adminSecret' "the database Job enabled without its Secret" --set setup.database.enabled=true
refuses 'setup.bucket.adminSecret' "the bucket Job enabled without its Secret" --set setup.bucket.enabled=true
refuses 'heldDays' "held days shorter than working days" --set setup.bucket.enabled=true \
  --set setup.bucket.adminSecret=s3-admin --set setup.bucket.workingDays=5 --set setup.bucket.heldDays=2
refuses 'setup' "an unknown setup key" --set setup.database.extra=1
refuses 'networkPolicy.oidc.peers' "an OIDC issuer without peers" \
  --set 'config.oidc.issuer=https://idp.example.test' --set 'secrets.oidc=oidc'
refuses 'networkPolicy.mirror.peers' "a mirror of your own without peers" --set 'mirror.url=https://mirror.example.test'
refuses "'nonsense' not allowed" "an unknown network policy key" --set 'networkPolicy.nonsense=1'
refuses 'routing.httpRoute.parentRefs' "an HTTPRoute with no parent" --set 'routing.httpRoute.enabled=true'
refuses 'rar_command' "a RAR command with no volume" --set 'config.archive.rar_command=/opt/rar/rar'
refuses 'rar_command' "a RAR command outside the mount" \
  --set 'config.archive.rar_command=/usr/bin/rar' --set 'rar.volume.emptyDir.sizeLimit=1Gi'

# What the rendered worker pod must contain.
rendered=$(helm template r "$chart" -f "$values" --namespace ns --show-only templates/worker.yaml)
contains() {
  if grep -qF -- "$1" <<<"$rendered"; then
    echo "contains: $2"
  else
    echo "MISSING: $2"
    fail=1
  fi
}
contains 'main.c[vl]d' "clamd waits for main, as a .cvd or a .cld"
contains 'daily.c[vl]d' "clamd waits for daily, as a .cvd or a .cld"
contains 'until freshclam --config-file' "freshclam fetches until one succeeds before it runs as a daemon"
contains '{name: CURL_CA_BUNDLE, value: /etc/mirror-ca/ca.crt}' "freshclam trusts the mirror's issuer"
contains '{name: TZ, value: UTC}' "clamd runs in UTC"

# Network policies, the pod-deletion cost's permission and the routing.
policies=$(helm template r "$chart" -f "$values" --namespace ns "${all_on[@]}" --show-only templates/networkpolicy.yaml)
cost=$(helm template r "$chart" -f "$values" --namespace ns --show-only templates/podcost.yaml)
routing=$(helm template r "$chart" -f "$values" --namespace ns "${all_on[@]}" --show-only templates/routing.yaml)
# holds_line TEXT LINE WHAT: the whole line, indentation included, is in TEXT, so that a clause added to it is seen.
holds_line() {
  local text=$1 line=$2 what=$3
  if grep -qxF -- "$line" <<<"$text"; then
    echo "contains: $what"
  else
    echo "MISSING: $what"
    fail=1
  fi
}

holds() {
  local text=$1 needle=$2 what=$3
  if grep -qF -- "$needle" <<<"$text"; then
    echo "contains: $what"
  else
    echo "MISSING: $what"
    fail=1
  fi
}
holds "$policies" 'name: r-chitonscan-default-deny' "default deny for the release's pods"
holds "$policies" '- {protocol: TCP, port: 6443}' "the worker reaches the API server on the port networkPolicy.kubeAPI gives"
holds "$policies" '- 10.43.0.0/16' "the outside rules exclude the cluster's ranges"
holds "$policies" '- 169.254.0.0/16' "the outside rules exclude the metadata and private ranges (net.deny)"
holds "$policies" 'cidr: 198.51.100.0/24' "net.allow ranges are allowed outside"
holds "$policies" 'cidr: 2001:db8::1/128' "a bare address in net.allow is written as a single-address range"
holds "$cost" "'authentication.kubernetes.io/pod-name' in request.userInfo.extra" "the admission policy refuses a token with no pod name"
holds "$cost" 'verbs: [patch]' "the worker may patch pods, and nothing else"
holds "$cost" 'validationActions: [Deny]' "the admission policy denies"
holds "$cost" "request.userInfo.extra['authentication.kubernetes.io/pod-name'][0] == object.metadata.name" "the admission policy matches the token's pod name to the Pod's"
holds "$cost" "variables.oldAnnotations.all" "the admission policy refuses another annotation removed"
holds "$cost" 'matches(' "the admission policy refuses a cost that is not a number"
holds_line "$cost" '        (has(object.metadata.ownerReferences) ? object.metadata.ownerReferences : []) == (has(oldObject.metadata.ownerReferences) ? oldObject.metadata.ownerReferences : [])' "the admission policy refuses owner references changed"
holds_line "$cost" '        (has(object.metadata.finalizers) ? object.metadata.finalizers : []) == (has(oldObject.metadata.finalizers) ? oldObject.metadata.finalizers : [])' "the admission policy refuses finalizers changed"
# lacks TEXT NEEDLE WHAT: NEEDLE is not in TEXT.
lacks() {
  local text=$1 needle=$2 what=$3
  if grep -qF -- "$needle" <<<"$text"; then
    echo "PRESENT: $what"
    fail=1
  else
    echo "contains: no $what"
  fi
}
# The optional Jobs: each alone, so that what belongs to one is not seen in the other.
withdb=(--set setup.database.enabled=true --set setup.database.adminSecret=db-admin --set setup.bucket.adminSecret=s3-admin)
withbucket=(--set setup.bucket.enabled=true --set setup.bucket.adminSecret=s3-admin --set setup.database.adminSecret=db-admin)
renderall() { helm template r "$chart" -f "$values" --namespace ns "$@"; }
dbjob=$(renderall "${withdb[@]}" --show-only templates/setup.yaml)
bucketjob=$(renderall "${withbucket[@]}" --show-only templates/setup.yaml)
default=$(renderall)
lacks "$default" 'setup-database' "database Job unless it is enabled"
lacks "$default" 'setup-bucket' "bucket Job unless it is enabled"
holds "$dbjob" 'secretName: db-admin' "the database Job mounts its administrative Secret"
holds "$bucketjob" 'secretName: s3-admin' "the bucket Job mounts its administrative Secret"
lacks "$bucketjob" 'db-admin' "database administrative Secret in the bucket Job"
lacks "$dbjob" 's3-admin' "bucket administrative Secret in the database Job"
for s in db-admin s3-admin; do
  lacks "$(renderall "${all_on[@]}" | awk '/^# Source: /{src=$3} src !~ /setup.yaml$/')" "$s" "administrative Secret $s outside the setup Jobs"
done
holds "$dbjob" 'helm.sh/hook-weight: "-20"' "the database Job runs before the migrations Job"
holds "$(renderall --show-only templates/migrate.yaml)" 'helm.sh/hook-weight: "0"' "the migrations Job's weight, which the database Job precedes"
holds "$dbjob" '- --web-url-file=/etc/chitond/setup/web/url' "the database Job gives every role's connection string"
holds "$dbjob" '- --migrate-url-file=/etc/chitond/setup/migrate/url' "the database Job gives the migrations role's connection string"
holds "$bucketjob" '- --held-days=30' "the bucket Job passes its days"
holds "$bucketjob" 'automountServiceAccountToken: false' "the setup Jobs mount no service account token"
holds "$dbjob" 'cidr: 192.0.2.10/32' "the database Job reaches PostgreSQL"
holds "$dbjob" '- {protocol: TCP, port: 5432}' "the database Job reaches PostgreSQL on its port"
lacks "$dbjob" 'port: 8333' "S3 rule in the database Job's policy"
holds "$bucketjob" '- {protocol: TCP, port: 8333}' "the bucket Job reaches S3 on its port"
lacks "$bucketjob" 'cidr: 192.0.2.10/32' "PostgreSQL rule in the bucket Job's policy"
holds "$dbjob" '- port: 53' "the database Job reaches DNS on port 53"
holds "$dbjob" 'k8s-app: kube-dns' "the database Job reaches the cluster's DNS"
holds "$bucketjob" '- port: 53' "the bucket Job reaches DNS on port 53"
holds "$bucketjob" 'k8s-app: kube-dns' "the bucket Job reaches the cluster's DNS"
holds "$dbjob" 'helm.sh/hook-weight: "-30"' "the policy is made before the Job"
lacks "$(renderall "${withdb[@]}" --set networkPolicy.enabled=false --set networkPolicy.gateway.peers=null \
  --set networkPolicy.kubeAPI.peers=null --set networkPolicy.postgres.peers=null --set networkPolicy.valkey.peers=null \
  --set networkPolicy.s3.peers=null --show-only templates/setup.yaml)" 'kind: NetworkPolicy' "policy for a Job when the policies are off"
holds "$routing" 'value: /metadefender' "/metadefender goes to ingress"
holds "$routing" 'path: /v1' "/v1 goes to ingress in the Ingress too"
holds "$rendered" '{path: pod-name, fieldRef: {fieldPath: metadata.name}}' "the worker's pod name is a file of the projected volume"
holds "$rendered" '{name: kube-token, mountPath: /var/run/secrets/kubernetes.io/serviceaccount, readOnly: true}' "the worker mounts its token"
if grep -qF -- 'name: kube-token' <<<"$(helm template r "$chart" -f "$values" --namespace ns --show-only templates/roles.yaml)"; then
  echo "TOKEN IN ingress OR web"
  fail=1
else
  echo "contains: ingress and web mount no token"
fi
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

# Only a setup Job's own hook policy selects its pods: of the policies that name a pod by its role, the Job's own is the
# only one for the role (the release's default deny selects the release's pods by its labels, and so no one role).
policy_roles() { # one line for each policy: its name and the role its own podSelector names
  renderall "${all_on[@]}" | awk '
    function flush() { if (kind == "NetworkPolicy") print name, comp }
    /^---$/ { flush(); kind = ""; name = ""; comp = "-"; sel = 0; next }
    /^kind: / { kind = $2 }
    /^  name: / && name == "" { name = $2 }
    /^  podSelector:/ { sel = 1; next }
    sel && /^  [a-z]/ { sel = 0 }
    sel && /app.kubernetes.io\/component:/ { comp = $2 }
    END { flush() }'
}
roles=$(policy_roles)
for j in database bucket; do
  n=$(grep -c " setup-$j\$" <<<"$roles" || true)
  if [ "$n" = 1 ] && grep -qx "r-chitonscan-setup-$j setup-$j" <<<"$roles"; then
    echo "contains: only its own hook policy selects the $j Job's pods"
  else
    echo "MISSING: only its own hook policy selects the $j Job's pods"
    echo "$roles"
    fail=1
  fi
done
# A policy that is off needs none of its endpoints, and a host name in net.allow is the application's alone to enforce.
if helm template r "$chart" -f "$values" --namespace ns --set networkPolicy.enabled=false \
  --set networkPolicy.gateway.peers=null --set networkPolicy.kubeAPI.peers=null \
  --set 'config.net.allow={host.example.test}' >/dev/null 2>&1; then
  echo "renders: policies off, no endpoints, a host name in net.allow"
else
  echo "NOT RENDERED: policies off, no endpoints, a host name in net.allow"
  fail=1
fi
exit $fail
