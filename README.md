# Kubernetes multi-tenancy with Capsule

This repository is a hands-on lab for [Capsule](https://github.com/projectcapsule/capsule) on a local [KinD](https://kind.sigs.k8s.io/) cluster. It installs Capsule 0.15.2 and the Capsule Proxy, then walks the features that matter when several teams share one cluster: tenants, owners, admission rules, quotas, replication, network isolation, and the API proxy.

Capsule was accepted into the [CNCF sandbox](https://www.cncf.io/projects/capsule/) in December 2022. It does not replace Kubernetes. It adds a `Tenant` and a set of admission webhooks so a cluster administrator can hand namespace self-service to a team without handing out cluster-admin.

| | |
| --- | --- |
| Project | [github.com/projectcapsule/capsule](https://github.com/projectcapsule/capsule) |
| Docs | [projectcapsule.dev](https://projectcapsule.dev/docs/overview/) |
| Doc index | [projectcapsule.dev/llms.txt](https://projectcapsule.dev/llms.txt) |
| Chart used here | `oci://ghcr.io/projectcapsule/charts/capsule` version 0.15.2 |
| Cluster | KinD `capsule`, Kubernetes **1.32.2** |

Capsule 0.15.2's release notes say the project supports the latest Kubernetes minor (1.36 at the time of that release). This lab runs on 1.32.2 because that is the KinD node image already available on this machine, and the install completed there. Treat newer Kubernetes as the version to use for a real cluster. See the [installation guide](https://projectcapsule.dev/docs/operating/setup/installation/).

## Start here

Read [how to build real multi-tenancy](docs/building-multi-tenancy.md), then run the labs and follow [the feature walkthrough](docs/walkthrough.md).

```bash
./scripts/create-cluster.sh
./scripts/install-capsule.sh
./scripts/run-labs.sh
```

You need Docker, [kind](https://kind.sigs.k8s.io/docs/user/quick-start/), Helm 3, `jq`, and `openssl`. The scripts download kubectl 1.32.2 into `.tools/` because a client more than one minor behind the API server mis-reports permissions. Host port **9001** must be free. That port is the Capsule Proxy.

`run-labs.sh` leaves the tenants in place. Switch back to the admin context with `kubectl config use-context kind-capsule`. Alice's kubeconfig, written only for the proxy lab, is `demo/output/alice-solar.kubeconfig` and is gitignored.

## What the labs cover

| Lab | What you see | Official page |
| --- | --- | --- |
| Tenant and TenantOwner | `solar` and `wind`, users alice and bob | [Tenants](https://projectcapsule.dev/docs/tenants/), [Permissions](https://projectcapsule.dev/docs/tenants/permissions/) |
| Namespace self-service | Prefix, label allow-list, namespace quota | [Quickstart](https://projectcapsule.dev/docs/quickstart/), [Rules](https://projectcapsule.dev/docs/tenants/rules/) |
| RBAC | Owner is admin in tenant namespaces only. A group owner. A view-only user | [Permissions](https://projectcapsule.dev/docs/tenants/permissions/) |
| Workload rules | Prod pods must be Guaranteed. Registries are allow-listed | [Workload enforcement](https://projectcapsule.dev/docs/rules/enforcement/workloads/) |
| GlobalResourceQuota | One pod budget shared by every solar namespace | [GlobalResourceQuota](https://projectcapsule.dev/docs/resource-management/globalresourcequota/) |
| ResourcePool | The team claims CPU from a pool the admin published | [Resource pools](https://projectcapsule.dev/docs/resource-management/resourcepools/) |
| GlobalCustomQuota | Count ConfigMaps that carry a label | [Custom quotas](https://projectcapsule.dev/docs/resource-management/customquotas/) |
| Replication | LimitRange in prod namespaces. A ConfigMap rendered per tenant | [GlobalTenantResource](https://projectcapsule.dev/docs/replications/global/), [TenantResource](https://projectcapsule.dev/docs/replications/tenant/) |
| Network | Default-deny, same-tenant allow, cross-tenant timeout | [Networking best practices](https://projectcapsule.dev/docs/operating/best-practices/networking/) |
| Edge tenant | Hostnames, IngressClass, Service types, StorageClass, priority, runtime, pull policy | [Enforcement](https://projectcapsule.dev/docs/tenants/enforcement/) |
| Placement | Pods pinned to nodes labeled `pool=tenant` | [PodNodeSelector](https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#podnodeselector) |
| Operations | Cordon, deletion protection, ServiceAccount promotion | [Administration](https://projectcapsule.dev/docs/tenants/administration/) |
| Capsule Proxy | `kubectl get ns` shows only that user's namespaces | [Proxy](https://projectcapsule.dev/docs/proxy/) |

Manifests live in `demo/manifests/`. The assertions live in `scripts/run-labs.sh`.

## Personas in the lab

| Subject | Role |
| --- | --- |
| Your kubeconfig | Cluster admin. Creates Tenants. |
| `alice` | Owner of tenant `solar`. Group `projectcapsule.dev`. |
| `bob` | Owner of tenant `wind`. |
| `erin` | Group `solar-devops`, matched onto solar by label. |
| `dave` | Not an owner. Gets `view` in every solar namespace. |
| `carol` | Owner of tenant `edge`, used for admission denials. |
| `nina` | Owner of tenant `placed`, used for node selection. |
| `system:serviceaccount:solar-system:gitops` | Promoted to a solar owner by alice. |

Capsule ignores users who are not listed in `CapsuleConfiguration`. This install recognizes the group `projectcapsule.dev`. Impersonation always passes that group: `kubectl --as alice --as-group projectcapsule.dev`. A real cluster uses OIDC or client certificates instead of `--as`. See [authentication](https://projectcapsule.dev/docs/operating/setup/authentication/).

## Delete the cluster

```bash
kind delete cluster --name capsule
```
