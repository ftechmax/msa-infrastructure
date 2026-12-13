# msa-infrastructure

Kubernetes cluster infrastructure for running [msa-templates](https://github.com/ftechmax/msa-templates) based services.
Each component consists of a `base` and one or more environment specific `overlays`, following the standard
Kustomize base/overlay pattern.

## Components

| Directory         | Purpose                                                                                                   |
| ----------------- | --------------------------------------------------------------------------------------------------------- |
| `istio/`          | Istio control plane, Gateway API CRDs, and north-south `Gateway` in `istio-ingress`.                      |
| `cert-manager/`   | [cert-manager](https://cert-manager.io/) for certificate issuance.                                        |
| `sealed-secrets/` | [Bitnami Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets) controller.                      |
| `reloader/`       | [Stakater Reloader](https://github.com/stakater/Reloader) restarts workloads on ConfigMap/Secret change.  |
| `rabbitmq/`       | RabbitMQ cluster + messaging-topology operators, admin user, management UI.                               |
| `opentelemetry/`  | OpenTelemetry Collector receiving OTLP (traces/metrics/logs) for services to export to.                   |
| `registry/`       | In-cluster OCI image registry for local development, used as `registry:5000`.                             |
| `k3s/`            | [system-upgrade-controller](https://github.com/rancher/system-upgrade-controller) + a k3s upgrade `Plan`. |

## Prerequisites

- A running Kubernetes cluster
- [`kubectl`](https://kubernetes.io/docs/tasks/tools/)
- [`helm`](https://helm.sh/docs/intro/install/)

For a local cluster, [`dev/`](dev/README.md) creates a k3s VM on Hyper-V (Windows)
or KVM/QEMU (Linux) with everything below deployed.

## Repository layout

```
<component>/
├── base/               # reusable manifests
├── crd/                # CRDs / operators that must be installed first
└── overlays/
    └── local/          # standard development environment overlay
```

## Deploying

The [VM scripts](dev/README.md) run [`dev/bootstrap.sh`](dev/bootstrap.sh) in the
guest. Bootstrap applies the local overlays in dependency order and waits for
CRDs, webhooks and workloads.

To run bootstrap from the host or target another cluster, pass its kubeconfig.
The local overlays can overwrite existing configuration and contain demo
credentials. On k3s, [disable the bundled Gateway API chart](dev/README.md#gateway-api)
before deploying the repository's Gateway API CRDs.

```sh
dev/bootstrap.sh --kubeconfig ~/.kube/msa-k3s
```

To deploy your own overlays instead, apply them in the order of the steps in
`dev/bootstrap.sh`, and wait for each step's workloads to be ready.

## Observability

Services export telemetry over OTLP to the collector in the `observability`
namespace at `otel-collector.observability:4317` (gRPC) or `:4318` (HTTP). By
default the collector only writes a summary of the traces, metrics and logs to
its own logs.

Services use the same OTLP endpoints when you add a backend. Backend overlays in
`opentelemetry/backends/` share resource names, so applying one replaces another.

### Grafana Cloud

Create an access policy token with write access to metrics, logs and traces, and
put it in `grafana-cloud.env`, which git ignores, with the endpoint and instance
ID from the OpenTelemetry page of your stack:

```sh
GRAFANA_CLOUD_OTLP_ENDPOINT=https://otlp-gateway-<zone>.grafana.net/otlp
GRAFANA_CLOUD_INSTANCE_ID=<instance-id>
GRAFANA_CLOUD_TOKEN=<token>
```

```sh
kubectl -n observability create secret generic otel-collector-backend --from-env-file=grafana-cloud.env
kubectl apply -k opentelemetry/backends/grafana-cloud
kubectl -n observability rollout restart deployment/otel-collector
```

This sends all telemetry, including log messages, to Grafana Cloud.

### Disconnecting a backend

```sh
kubectl delete -k opentelemetry/backends/grafana-cloud
kubectl -n observability delete secret otel-collector-backend
kubectl -n observability rollout restart deployment/otel-collector
```

## Network policies

Every namespace this repository deploys, except `system-upgrade` (see
[Not covered](#not-covered)), carries Kubernetes `NetworkPolicy`s. A
`default-deny` policy isolates every pod in the namespace in both directions,
allowing only DNS out; per-workload policies then open the connections below.
Internet egress is denied by default. Kubelet health probes keep working,
because the CNI always allows traffic from a pod's own node.

In `kube-system` only the sealed-secrets controller is selected, and the
registry policy selects only the registry pod, so both are safe in a namespace
shared with other workloads.

| Namespace         | Workload                    | Inbound                                                                                                | Outbound                                  |
| ----------------- | --------------------------- | ------------------------------------------------------------------------------------------------------ | ----------------------------------------- |
| `istio-ingress`   | Gateway                     | Anyone on `80`, `443`, `15021`                                                                         | istiod on `15012`; any pod in the cluster |
| `istio-system`    | istiod                      | Gateway on `15012`; private ranges on `15017` (webhooks)                                               | API server on `6443`                      |
| `rabbitmq-system` | RabbitMQ                    | Allowed namespaces on `5672`; gateway + topology operator on `15672`; RabbitMQ on `4369`, `25672`      | RabbitMQ on `4369`, `25672`               |
| `rabbitmq-system` | RabbitMQ operators          | Private ranges on `9443` (webhooks)                                                                    | API server on `6443`                      |
| `rabbitmq-system` | messaging-topology-operator | (as above)                                                                                             | RabbitMQ management on `15672`            |
| `observability`   | OpenTelemetry Collector     | Allowed namespaces on `4317`, `4318`                                                                   | Nothing beyond DNS, or its backend        |
| `cert-manager`    | cert-manager                | Private ranges on `10250` (webhook)                                                                    | API server on `6443`                      |
| `reloader-system` | Reloader                    | Nothing                                                                                                | API server on `6443`                      |
| `registry`        | Registry                    | Private ranges on `5000`                                                                               | Nothing                                   |
| `kube-system`     | sealed-secrets controller   | Private ranges on `8080` (`kubeseal` via the API server)                                               | API server on `6443`                      |

The Istio policies live in `istio/network-policies/` rather than `istio/base/`,
because the base's label transformer would add `app.kubernetes.io/part-of` to
their pod selectors.

### Allowing application namespaces

The `local` overlays grant AMQP and OTLP access through namespace labels:

| Capability | Label                               | Policy                                                |
| ---------- | ----------------------------------- | ----------------------------------------------------- |
| AMQP       | `msa.ftechmax.net/amqp-client=true` | `rabbitmq/overlays/local/client-namespaces.yaml`      |
| OTLP       | `msa.ftechmax.net/otlp-client=true` | `opentelemetry/overlays/local/client-namespaces.yaml` |

Services generated from msa-templates set both labels in their `namespace.yaml`.
Label any other namespace yourself:

```sh
kubectl label namespace <app-namespace> msa.ftechmax.net/amqp-client=true msa.ftechmax.net/otlp-client=true
```

Anyone who can label a namespace can grant it access this way. On a shared
cluster, list the namespaces by name in that environment's overlay instead, with
one `namespaceSelector` per namespace. Kubernetes sets the
`kubernetes.io/metadata.name` label itself, so it can't be forged:

```yaml
ingress:
  - from:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: <app-namespace>
    ports:
      - port: 5672
```

A rule with an empty or missing `from` allows every source, so never leave one
behind when removing a namespace.

### API server access and webhooks

The API server runs outside the pod network, on port `6443` of the node with
k3s. Rules for API server egress and for admission webhooks the API server
calls match the private address ranges (`10.0.0.0/8`, `172.16.0.0/12`,
`192.168.0.0/16`), so nothing can use those ports to reach the internet.

To narrow API server egress to the node network, uncomment and fill in the
commented patch in each local overlay: `istio`, `rabbitmq`, `cert-manager`,
`reloader`, and `sealed-secrets`. On a cluster whose API server listens on
another port, patch the same policies.

### Adding outbound dependencies

- Another backend for the collector needs an egress rule in a policy selecting
  `app: otel-collector`, as in `opentelemetry/backends/`.
- For ACME, add `../../acme` to your cert-manager overlay's `resources`. The
  policy allows the controller to reach the ACME server and, for DNS-01, the DNS
  provider's API and the zone's nameservers at public addresses.

  HTTP-01 also needs egress to the challenge URL on port 80, which that policy
  doesn't include.

- A new Gateway listener on another port needs that port added to the
  `gateway` policy.

### Not covered

- `system-upgrade`: its upgrade jobs download k3s from the internet.
- The k3s components in `kube-system` (CoreDNS, metrics-server,
  local-path-provisioner, `svclb`): CoreDNS forwards to upstream resolvers and
  the others are managed by k3s, so a mistake there takes the cluster down.

DNS stays allowed for every pod that resolves names, so a compromised
dependency could still leak data through DNS queries. Blocking that needs a
DNS-level filter, not a network policy.

The policies need a CNI that enforces them; k3s does this out of the box.

## RabbitMQ users

Services create their RabbitMQ user with `User` and `Permission` resources in
their own namespace. A `User` can carry the `administrator` tag, so a namespace
that may create one can take over the whole broker.

The base therefore only accepts these resources from `rabbitmq-system`. The
`local` overlay accepts them from every namespace; any other overlay has to list
the namespaces it trusts, separated by commas without spaces:

```yaml
patches:
  - target:
      kind: RabbitmqCluster
    patch: |-
      apiVersion: rabbitmq.com/v1beta1
      kind: RabbitmqCluster
      metadata:
        name: rabbitmq
        annotations:
          rabbitmq.com/topology-allowed-namespaces: <app-namespace>,<other-namespace>
```

This is separate from [AMQP access](#allowing-application-namespaces): a service
needs both. If a namespace is missing from the list, its `User` and `Permission`
resources stop reconciling, so add the list to an existing overlay before
updating it to a base without the `'*'` default.

## Accessing services

Configure the HTTPS domain and TLS Secret name in
`istio/overlays/local/settings.yaml` (default: `kube.internal` and
`gateway-tls`). The local overlay issues that Secret in `istio-ingress` for
the domain and its subdomains from `local-ca`, a self-signed CA that
`cert-manager/overlays/local` creates, so clients warn until they trust it. Its
certificate is the `ca.crt` key of `cert-manager/local-ca`:

```sh
kubectl -n cert-manager get secret local-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > local-ca.crt
```

The `http` listener only accepts routes from `istio-ingress`, so application
routes attach to HTTPS alone. HTTP requests for the configured domain and its
subdomains redirect to HTTPS with status 301.

Web UIs are exposed through the Istio `Gateway` in `istio-ingress` (HTTPS on
port 443) via `HTTPRoute`s on the `*.kube.internal` domain. If you change the
domain, update the hostname in `rabbitmq/management/httproute.yaml` to match.

| Service             | Hostname                 |
| ------------------- | ------------------------ |
| RabbitMQ management | `rabbitmq.kube.internal` |

The [local VM](dev/README.md) resolves these names for you. On other clusters,
point them at the gateway's ingress IP, e.g. in `/etc/hosts`:

```
<gateway-ip> rabbitmq.kube.internal
```

Workloads reference images as `registry:5000/<name>:latest`. On the
[local VM](dev/README.md#registry), k3s pulls that name through the registry's
NodePort.

## Secrets

The `local` overlays include **plaintext** demo credentials for convenience on local development clusters.
Use the deployed Sealed Secrets controller with [`kubeseal`](https://github.com/bitnami/sealed-secrets#kubeseal) to encrypt secrets for production use.

### Backing up the Sealed Secrets keys

Export the controller's keys so a rebuilt cluster can decrypt existing sealed
secrets:

```sh
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets.key
```

This file decrypts every sealed secret, so store it outside the cluster in a
password manager or other encrypted storage, never in git. The controller adds a
key every 30 days and seals new secrets with it, so repeat the export at least
that often.

On the rebuilt cluster, deploy `sealed-secrets/`, then restore the keys and
restart the controller, which reads them only at startup:

```sh
kubectl apply -f sealed-secrets.key
kubectl -n kube-system rollout restart deployment/sealed-secrets-controller
```
