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

## Sizing

Memory limits equal requests. The worker's is 512 MiB for each of `config.worker.slots`, at least 1 GiB. The
inspector's is 608 MiB and 20 MiB for each of `slots` × `walk_checks`, which is 768 MiB at the defaults. The
inspector's scratch is 12 GiB for each slot. Set `worker.resources.chitond`, `worker.resources.inspector` or
`worker.scratchSize` to override them; a small disk needs a lower `scratchSize` and fewer slots.

## Checks

`scripts/check.sh` lints the chart, renders it for Kubernetes 1.30 and 1.34 and checks the result against their
schemas, and checks that each missing or wrong value is refused by name. It needs `helm` and `docker`.

## Licence

Apache License 2.0. See [LICENSE](LICENSE).
