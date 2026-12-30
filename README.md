# chitonscan-helm

The Helm chart for [ChitonScan](https://github.com/chitonscan/chitonscan), a ClamAV-based file scanning service for
Kubernetes. The application publishes the images and documents what a deployment needs; this repository holds the
chart that deploys them.

The chart is at `charts/chitonscan`. It deploys ChitonScan only: PostgreSQL, Valkey and an S3 service are yours, and
the chart installs none of them. [docs/deployment.md](docs/deployment.md) shows how the release meets what is yours.

## What the cluster must provide

- Kubernetes 1.30 or later. Native sidecars, which the worker pod uses, are enabled by default from 1.29 and stable from
  1.33.
- PostgreSQL 16 or later with the database and the four login roles of the application's database access section
  created, Valkey 8 or later, and an S3 service with the bucket and its lifecycle rules. `chitond setup database` and
  `chitond setup bucket` do the setup; you run them. The PostgreSQL server must have the `pg_trgm` extension available,
  one of its contrib modules, for the versions of the application that index the scan list's search (database migration
  `00010`); the migrations create the extension.
- A TLS Secret for each of ingress, web, worker and the signature mirror, from any issuer.
- A gateway or an ingress controller that sends `/v1` and `/metadefender` to the `ingress` Service on port 8080 and
  everything else to `web`.

The chart creates none of these, nor network policies or admission policies, and has no option
to; see [the deployment page](docs/deployment.md), which has an [example set of network
policies](docs/examples/networkpolicy.yaml) to adapt.

## Install

The chart is published to ghcr.io as an OCI artifact. With your values in `values.yaml`:

```sh
helm install chitonscan oci://ghcr.io/chitonscan/charts/chitonscan --version 0.0.10 \
  --namespace chitonscan --create-namespace -f values.yaml
```

## Upgrading to the scan search index

Database migration `00010` indexes the scan list's search. The migrations Job, a `pre-upgrade` hook, builds the index
over every scan record, so the upgrade that applies it takes longer the more records there are. Scans carry on while it
is built.

As a guide, the build took 15 seconds for 1 million scan records on an amd64 machine, and 23 to 35 seconds on a 4-core
arm64 board. `helm upgrade` waits 5 minutes unless told otherwise, so on a large installation give it longer:

```sh
helm upgrade chitonscan oci://ghcr.io/chitonscan/charts/chitonscan --version <version> \
  --namespace chitonscan -f values.yaml --timeout 30m
```

**If `helm upgrade` times out, the migrations Job keeps running. Wait for it to complete before you run `helm upgrade`
again.** The Job's hook policy is `before-hook-creation`, so running it early deletes the Job, and the index build
starts again from the beginning. With a release named `chitonscan`, as above, the Job is `chitonscan-migrate`:

```sh
kubectl --namespace chitonscan wait --for=condition=complete job/chitonscan-migrate --timeout=30m
```

It returns early only on success. If the Job has failed, fix the cause and run `helm upgrade` again. From 0.0.5 that is
safe, because the migration drops an unfinished index before it builds it.

From 0.0.7 no check is needed: `chitond migrate` rebuilds any invalid index it finds, on every run, even when no
migration is pending. Rebuilding a large index takes about as long as building it did, so keep the longer `--timeout`.

Before 0.0.7, an interrupted build of `scans_received` was not replaced, so on an earlier version check it first.
Connected to the database as `chitond_migrate`:

```sql
SELECT indisvalid FROM pg_index
WHERE indexrelid = to_regclass('scans_received');
```

If it gives `f`, rebuild the index before running `helm upgrade` again:

```sql
REINDEX INDEX CONCURRENTLY scans_received;
```

If it gives `t` or no row, there is nothing to do.

To see whether the Job failed, and why:

```sh
kubectl --namespace chitonscan get job chitonscan-migrate
kubectl --namespace chitonscan logs job/chitonscan-migrate -c migrate
kubectl --namespace chitonscan logs job/chitonscan-migrate -c apply
```

`migrate` changes the schema, and `apply` then writes the initial configuration. `apply` has no logs until `migrate` has
succeeded.

The Job's pod is removed when the Job gives up, so after that its logs are only in your cluster's log collection.

## Values

`charts/chitonscan/values.yaml` lists every value, and `values.schema.json` refuses an install without the required
ones, or with one that does not exist, naming it. The required ones are the images' ClamAV tag or digest, the Valkey
address, the S3 URL, the public URL, the cluster's pod and service ranges, and the Secrets.

The Secrets are yours, named in `secrets`:

| Value | Keys |
|---|---|
| `secrets.database.<role>` for `ingress`, `worker`, `web` and `migrate` | `url` |
| `secrets.valkey.<role>` for `ingress`, `worker` and `web` | `password` |
| `secrets.encryption` | `keys` |
| `secrets.s3` | `credentials` |
| `secrets.storage`, optional: a list, for the S3 keys of storage locations | each a file of `storage.credentials_dir` |
| `secrets.oidc`, when `config.oidc.issuer` is set | `client-secret` |
| `secrets.tls.<role>` for `ingress`, `web`, `worker` and `mirror` (not needed when `mirror.url` is set) | `tls.crt`, `tls.key`, `ca.crt` |

A TLS certificate names the role's Service and its `.<namespace>.svc` form. The Service is `<release>-<role>` when the
release name contains `chitonscan`, as in the install command above, and `<release>-chitonscan-<role>` otherwise. The
part before `-<role>` is cut to 40 characters, and a `-` left at its end is dropped. Web trusts the `ca.crt` of its own
Secret, and the workers' `freshclam` the `ca.crt` of the mirror's.

The chart creates one Secret, `<release>-initial-admin`, with the default administrator's password, on the first
install only; the notes say how to read it. `application` holds the initial application configuration, which the
migrations Job writes with `chitond config apply`.

**Administrators from the OIDC provider.** Off by default. `config.oidc.admin_groups` and
`config.oidc.account_admin_groups` name values of the claim `config.oidc.groups_claim`; a user with any of them is an
administrator, or an account administrator, from their first sign-in, and stops being one within five minutes of leaving
the group. Set both for full administrators. Whoever can change those groups at the provider can then make ChitonScan
administrators, and their second factor is the provider's to require: `auth.require_mfa` covers local users only.

Beyond the settings, the chart offers `extraVolumes` and `extraVolumeMounts` (for CA files that `config` names),
`podAnnotations` and `podLabels` for every pod, and each role's `nodeSelector`, `tolerations`, `affinity` and
`topologySpreadConstraints`.

## Storage locations

`secrets.storage` names Secrets of S3 keys. Each key of each Secret is a file that a location's `credentials` names, so
no two Secrets may have the same key. Ingress, the workers and the copy worker mount them.

A location on a volume needs the copy worker, which the chart runs when `copy.extraVolumes` is not empty. Give it the
volumes and where they are mounted; a location's `path` is under one of those mounts. Only this pod mounts them, and the
chart creates none:

```yaml
copy:
  extraVolumes:
    - {name: archive, persistentVolumeClaim: {claimName: archive}}
  extraVolumeMounts:
    - {name: archive, mountPath: /srv/archive}
```

**The volume must be writable by user `65532`.** The chart does not change the ownership of your volumes: it sets no
`fsGroup` on this pod. `copy.podSecurityContext` is merged over the pod's security context: set `supplementalGroups` for
an NFS share that a group may write, or `fsGroup` for a new block volume. `fsGroup` changes the files already on a
volume: where the volume's driver supports it, Kubernetes gives every file that group, readable and writable by it, unless
`fsGroupChangePolicy` is `OnRootMismatch` and the volume's root already matches.

The copy worker has one replica at most, and its strategy is `Recreate`. An upgrade starts the new one only once the old
one has finished its running copies, and a copy that waits longer than 15 minutes for it is held for its user.

## The pod-deletion cost

Off by default (`podDeletionCost.enabled`). The worker can set `controller.kubernetes.io/pod-deletion-cost` on its own
Pod, so that a scale-down removes idle workers first. Without it no pod of the release mounts a service account token.
When on, the worker's token is mounted, as a projected volume that also holds its namespace and its Pod's name (from the
Downward API), and the chart creates a Role and its RoleBinding that grant that service account `patch` on `pods`, and
nothing else.

**The Role is not limited to the worker's own Pod.** It lets the service account patch any Pod in the namespace; the
worker's own code is what keeps it to its Pod and to that annotation. Enable it only where that is acceptable, or add an
admission policy of your own to narrow it.

## Autoscaling

Off by default (`autoscaling.enabled`). When on, the chart renders a KEDA `ScaledObject` for the workers, one for
ingress and one for web, with the minimum and maximum of `autoscaling.<role>`, and leaves `replicas` out of those three
Deployments, so that KEDA owns them. Where the copy worker is rendered it has one too, from 0 to 1 replicas, on the
copies waiting or running. KEDA is yours: install it first, and the cluster must serve resource metrics, which
web's `cpu` trigger at 70% needs. The workers (target 1 for each replica) and ingress (target 200 requests a second for
each replica) read ingress's `/status` at `https://<ingress Service>.<namespace>.svc:9090/status`, so KEDA's
operator must be allowed to reach that port and must trust the issuer of ingress's certificate, which has to name that
Service. KEDA trusts the system roots and the directories its operator is given with `--ca-dir`: with its Helm chart, set
`certificates.operator.caDirs` to a directory, and mount a Secret that holds your issuer's CA certificate there with
`volumes.keda.extraVolumes` and `volumes.keda.extraVolumeMounts`.

## Sizing

Memory limits equal requests, except freshclam's: 128 MiB requested and 384 MiB allowed, since it peaks only while it
verifies a new database. The worker's is 512 MiB for each of `config.worker.slots`, at least 1 GiB. The
inspector's is 608 MiB and 20 MiB for each of `slots` × `walk_checks`, which is 768 MiB at the defaults. The
inspector's scratch is 12 GiB for each slot. Set `worker.resources.chitond`, `worker.resources.inspector` or
`worker.scratchSize` to override them; a small disk needs a lower `scratchSize` and fewer slots.

## Checks

`scripts/check.sh` lints the chart, renders it for Kubernetes 1.30 and 1.34 with every optional object on and checks the
result and the example network policies against their schemas, checks that each missing or wrong value is refused by
name, and checks what the render must and must not contain: the worker pod's commands, each role's grace period, the
token and the Role only with the pod-deletion cost, and none of what the chart
leaves to you. It needs `helm` and `docker`. The install test, `ci/install/run.sh`, installs the chart in a kind cluster
with the three stores, KEDA and `openssl` certificates, waits for every role, signs in as the initial administrator, scans
the EICAR test file and a clean file through ingress, checks that KEDA reads the figures it scales on, moves an upload to a volume through the copy worker, and upgrades once;
CI runs it.

## Releases

Pushing a tag `vX.Y.Z` on `main` publishes the chart: the `release` workflow checks that the tag names the chart's
`version` (`X.Y.Z`), runs `scripts/check.sh`, then packages the chart and pushes it to `oci://ghcr.io/chitonscan/charts`.
`appVersion` is the tag of the images the chart installs by default.

## Licence

Apache License 2.0. See [LICENSE](LICENSE).
