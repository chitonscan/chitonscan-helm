# chitonscan-helm

The Helm chart for [ChitonScan](https://github.com/chitonscan/chitonscan), a ClamAV-based file scanning service for
Kubernetes. The application publishes the images and documents what a deployment needs; this repository holds the
chart that deploys them.

The chart is at `charts/chitonscan`. It deploys ChitonScan only: PostgreSQL, Valkey and an S3 service are yours, and
the chart installs none of them.

## What the cluster must provide

- Kubernetes 1.30 or later. 1.30 is the first release in which `ValidatingAdmissionPolicy` is stable and enabled by
  default, and native sidecars, which the worker pod uses, are enabled by default from 1.29 and stable from 1.33.
- cert-manager, and an issuer for the pods' certificates (`tls.issuerRef`). The chart creates no issuer.
- PostgreSQL 16 or later with the database and the four login roles of the application's database access section
  created, Valkey 8 or later, and an S3 service.

## Values

`charts/chitonscan/values.yaml` lists every value, and `values.schema.json` refuses an install without the required
ones, or with one that does not exist, naming it. The required ones are the images' ClamAV tag or digest, the Valkey
address, the S3 URL, the public URL, the cluster's pod and service ranges, the issuer, and the Secrets.

The Secrets are yours, named in `secrets`:

| Value | Keys |
|---|---|
| `secrets.database.<role>` for `ingress`, `worker`, `web` and `migrate` | `url` |
| `secrets.valkey.<role>` for `ingress`, `worker` and `web` | `password` |
| `secrets.encryption` | `keys` |
| `secrets.s3` | `credentials` |
| `secrets.oidc`, when `config.oidc.issuer` is set | `client-secret` |

The chart creates one Secret, `<release>-initial-admin`, with the default administrator's password, on the first
install only; the notes say how to read it. `application` holds the initial application configuration, which the
migrations Job writes with `chitond config apply`.

## Network policies

On by default: default deny for the release's pods, then the rules of the system design's table. Each endpoint the chart
cannot know is a value with `peers`, a list of NetworkPolicy peers (a `podSelector` and `namespaceSelector` for
something in the cluster, an `ipBlock` for something outside it), and its `port`, and is required while the policies
are on: `networkPolicy.gateway`, `postgres`, `valkey`, `s3` and `kubeAPI`; `oidc` when `config.oidc.issuer` is set; and
`mirror` when `mirror.url` is set. `monitoring` and `keda` are optional. The API server's address, and the port a policy
reaches it on, differ by cluster, so `kubeAPI` has no default; many clusters need the port of the endpoint behind the
`kubernetes` Service, such as 6443, not 443.

The worker's rule to the outside is everything except `config.net.cluster_ranges` and `config.net.deny`, on
`config.net.egress_ports`, plus the addresses and ranges in `config.net.allow`. A policy cannot name a host, so while the
policies are on a host name there is refused, naming it, and fetches to it would otherwise hang: give its address
range. With the policies off, only the application enforces `net.allow`. The signature mirror's rule to the ClamAV CDN is built the same way, on
port 443. The kubelet's probes need the cluster's network plug-in to let a node reach its own pods, which most do.

Set `networkPolicy.enabled` to `false` to install no policies.

## Routing

Set `routing.httpRoute.enabled` (with `parentRefs`) or `routing.ingress.enabled`. Either sends `/v1` and
`/metadefender` to ingress and everything else to web, for the host of `config.web.public_url`. The backends speak
TLS, which the gateway or ingress controller must be told: an annotation of `routing.ingress.annotations`, or the
gateway's own policy objects.

## The pod-deletion cost

The worker sets `controller.kubernetes.io/pod-deletion-cost` on its own Pod, so that a scale-down removes idle workers
first. It is the only pod of the release that mounts a service account token. The chart grants it `patch` on
pods, and nothing else, since it sends one merge patch and reads nothing first. A `ValidatingAdmissionPolicy` allows
only its own Pod, matched by the pod name in the token, and only that annotation, with a whole number as its value;
the Pod's `spec`, labels, owner references and finalizers must stay as they are.
The worker finds its Pod's name and namespace in files of its projected volume, the name from the Downward API.

## Optional setup Jobs

For an operator who has no other way to provision the database and the bucket. Both are off by default, and each runs
`chitond setup` as a hook before an install and before an upgrade.

- `setup.database.enabled` creates the database and the four login roles, with the passwords in the four
  `secrets.database.*` Secrets, as `chitond_migrate` owner of the database, or sets the password of a role that exists.
  `setup.database.adminSecret` names a Secret with the key `url`: the connection string of a user that may create roles
  and databases. It runs before the migrations Job.
- `setup.bucket.enabled` writes the working bucket's lifecycle rules for `config.s3.url`, from the days in
  `setup.bucket.workingDays` and `setup.bucket.heldDays`; the rules of the operator's own are kept.
  `setup.bucket.adminSecret` names a Secret with the key `credentials`: an administrative key pair as JSON
  (`accessKey`, `secretKey`). A CA named in `config.s3.url` must be mounted with `extraVolumes`, as for the roles.

Each administrative Secret is mounted only in its own Job's pod, which mounts no service account token, and no running
role has either. While the network policies are on, each Job has one of its own, made as a hook just before it: the
database Job reaches PostgreSQL by `networkPolicy.postgres` and DNS, and the bucket Job reaches the S3 service by
`networkPolicy.s3` and DNS, and nothing else. A Job's policy exists before its pod does, on an upgrade as well as an
install, so that the default deny never leaves it waiting for a connection that cannot be made.

## Sizing

Memory limits equal requests. The worker's is 512 MiB for each of `config.worker.slots`, at least 1 GiB. The
inspector's is 608 MiB and 20 MiB for each of `slots` × `walk_checks`, which is 768 MiB at the defaults. The
inspector's scratch is 12 GiB for each slot. Set `worker.resources.chitond`, `worker.resources.inspector` or
`worker.scratchSize` to override them; a small disk needs a lower `scratchSize` and fewer slots.

## Checks

`scripts/check.sh` lints the chart, renders it for Kubernetes 1.30 and 1.34 with every optional object on and checks
the result against their schemas, checks that each missing or wrong value is refused by name, and checks what the
network policies, the pod-deletion cost's permission and the routing must contain. It needs `helm` and `docker`.

## Licence

Apache License 2.0. See [LICENSE](LICENSE).
