# Deployment

The chart deploys ChitonScan and nothing else. The gateway, the certificates, the network policies, the three stores and
KEDA are the operator's; the diagram shows how they meet the release. It describes a deployment and does not prescribe
one.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="deployment-dark.svg">
  <img src="deployment.svg" alt="Deployment: clients reach a gateway the operator runs, which sends /v1 and /metadefender requests to ingress and everything else to web, on port 8080. In the release's namespace, ingress, web and the workers use the operator's Valkey, PostgreSQL and S3 (by default on 6379, 5432 and 443); the migrations Job reaches PostgreSQL only. Web reads the /status of ingress and of the workers on 9090 and, if used, reaches the OIDC provider on 443. The workers reach the signature mirror on 8443, external hosts for artefacts and callbacks on the ports net.egress_ports allows and, when the pod-deletion cost is on, the Kubernetes API on the API server port, often 6443, since a network policy matches the port the kubernetes Service forwards to; the mirror fetches from the ClamAV CDN on 443. TLS Secrets, one for each of ingress, web, worker and the mirror, come from any issuer and are mounted by each role. KEDA reads ingress's /status on 9090 and scales ingress and the workers. Every pod also needs cluster DNS on 53. These are the connections a network policy would need to allow, on ports that are the operator's to choose; the chart creates none.">
</picture>

- **Routing.** The gateway sends `/v1` and `/metadefender` to the `ingress` Service and everything else to `web`, on
  port 8080.
- **Certificates.** Each of ingress, web, worker and the mirror reads a TLS Secret (`secrets.tls.<role>`) that the
  operator makes with any issuer.
- **The copy worker**, run for locations on volumes (not in the diagram), reads the workers' Secrets and uses Valkey,
  PostgreSQL, S3 and its volumes. Nothing connects to it but the kubelet, and a scraper of `/metrics` if you have one.
- **Connections.** The arrows are the connections a network policy would need to allow, on ports that are the operator's
  to choose; [an example](examples/networkpolicy.yaml) of a policy set to adapt is not rendered by the chart.
