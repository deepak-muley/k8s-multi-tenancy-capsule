# Feature walkthrough

Run `./scripts/run-labs.sh` after the cluster and Capsule are installed. This page is what each step is proving, with the command shape and the result from the KinD cluster. Manifests are in `demo/manifests/`. The script is the executable form of this page.

Impersonation is always:

```bash
kubectl --as alice --as-group projectcapsule.dev ...
```

The group is required. Capsule only acts on subjects listed in `CapsuleConfiguration`, and this install lists the group `projectcapsule.dev`. [Configuration](https://projectcapsule.dev/docs/operating/setup/configuration/).

Owners can `create` and `patch` namespaces. They cannot `get` them, because namespace read is cluster-scoped and Capsule does not grant it. `kubectl apply` and `kubectl label` GET first and fail with `Forbidden` before the webhook runs. The lab uses `kubectl create` and `kubectl patch`.

## 0. Install

`demo/kind.yaml` starts a control plane and a worker. The worker publishes container port 9001 on `127.0.0.1:9001` for the proxy. The control plane enables `PodNodeSelector` next to KinD's `NodeRestriction`. That plugin is not on by default. Without it, Capsule still writes the namespace annotation and pods schedule anywhere. [PodNodeSelector](https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#podnodeselector).

`demo/values.yaml` installs the chart the same way as the [quickstart](https://projectcapsule.dev/docs/quickstart/), and turns on three extra things the later labs need:

- RBAC so owners can create TenantResources, ResourcePoolClaims, and CustomQuotas
- the custom-quota calculations webhook
- ServiceAccount promotion

The proxy runs as a host-network DaemonSet. On this KinD cluster it is scheduled only on the worker, which is the node whose port is published.

Helm `--wait` can sit forever because the proxy certgen Job sets `ttlSecondsAfterFinished` and disappears before Helm notices it completed. `scripts/install-capsule.sh` waits on the Deployment and the DaemonSet instead.

## 1. Tenant, owner, namespace

Files: `demo/manifests/02-tenants.yaml`.

[Tenant](https://projectcapsule.dev/docs/tenants/) `solar` is owned by user `alice`. [TenantOwner](https://projectcapsule.dev/docs/tenants/permissions/) objects for alice, bob, and the group `solar-devops` carry labels. Solar's `permissions.matchOwners` selects `team=solar-devops`, so erin (who presents that group) becomes an owner without being named on the Tenant. There is also an implicit match: a TenantOwner labeled `projectcapsule.dev/tenant: solar` belongs to solar.

```bash
kubectl --as alice --as-group projectcapsule.dev create namespace development
```

```text
The Namespace name must start with 'solar-' when ForceTenantPrefix is enabled
```

`solar-dev` is accepted. Capsule adds `capsule.clastix.io/tenant=solar`, `environment=dev`, and the Pod Security labels from `namespaceOptions.additionalMetadata`. [Pod Security Admission](https://kubernetes.io/docs/concepts/security/pod-security-admission/) then enforces `baseline` and warns at `restricted`.

Patching `environment=staging` is rejected. The rule allow-list is `dev`, `test`, `prod`. [Rules](https://projectcapsule.dev/docs/tenants/rules/). `environment=test` is accepted.

Three namespaces fill `namespaceOptions.quota: 3` (`solar-dev`, `solar-prod`, `solar-system`). The next create returns `Cannot exceed Namespace quota`. Bob creating `solar-stolen` is rejected because bob's tenant is wind, so his prefix is `wind-`.

`kubectl get tenant` shows `NAMESPACE QUOTA` 3 and `NAMESPACE COUNT` 3. Alice cannot label the Tenant object. That is cluster-scoped and she has no RBAC for it. Owner matching, prefix assignment, and why `get` fails are in [how tenants and permissions work](tenants-and-permissions.md).

## 2. Who can do what inside the tenant

Capsule writes RoleBindings in each solar namespace:

| Subject | ClusterRole |
| --- | --- |
| alice | `admin`, `capsule-namespace-deleter` |
| group `solar-devops` | the same |
| dave | `view`, from `additionalRoleBindings` |

`admin` here is the namespace-scoped binding of the cluster `admin` role. It does not include cluster-scoped reads. Dave can `get pods` and cannot `create pods`. Erin can `create namespaces` because the group is an owner.

This is the shift the [overview](https://projectcapsule.dev/docs/overview/) describes. The cluster admin creates the Tenant once. The owner creates namespaces after that. A teammate who should only look gets a binding, not ownership. See [how tenants and permissions work](tenants-and-permissions.md).

## 3. Workload rules

Solar's second rule selects `environment=prod` and allows only `Guaranteed` QoS. [Workload enforcement](https://projectcapsule.dev/docs/rules/enforcement/workloads/).

A pod in `solar-prod` with no requests is BestEffort and is denied:

```text
QoS class "BestEffort" at status.qosClass is not allowed.
Allowed QoS classes: Guaranteed
```

The same pod with requests equal to limits is admitted. A pod that names `quay.io/...` is denied because `containerRegistries.allowed` is `docker.io` and `registry.k8s.io`. Images have to be fully qualified. `pause:3.10` would not match `registry.k8s.io`.

`containerRegistries` prints a deprecation warning in 0.15. The replacement is a registry rule. The behavior above is what the [enforcement guide](https://projectcapsule.dev/docs/tenants/enforcement/#images-registries) still specifies. Rules, legacy fields, and Pod Security labels are in [how admission works](admission.md).

## 4. One budget for the whole tenant

`demo/manifests/03-quotas.yaml` is a [GlobalResourceQuota](https://projectcapsule.dev/docs/resource-management/globalresourcequota/) with `pods: "6"` on every namespace labeled `capsule.clastix.io/tenant=solar`.

A normal ResourceQuota copied into each namespace would allow 6 pods per namespace. The lab creates 3 Guaranteed pods in `solar-prod` and 3 small pods in `solar-dev`. The seventh, in `solar-prod`, is denied:

```text
resource exceeds GlobalResourceQuota "solar-objects":
pods (requested=1, current=6, projected=7, hard=6, exceededBy=1)
```

Denied creates reserve quota for about two minutes. The script deletes and recreates the quota object after the check so later labs are not blocked by those reservations. On a busy cluster, size the budget with that reservation window in mind. The admission path, ResourcePool claims, and custom counts are in [how resource quotas work](resource-quotas.md).

## 5. Resource pool

`demo/manifests/04-resource-pool.yaml`. The admin defines 500m CPU and 256Mi. `config.defaultsZero: true` means a selected namespace starts at zero until someone claims. The selector requires `demo.example/pool=claim`, so `solar-prod` is not forced to declare requests just to run a Guaranteed pause pod. [Resource pools](https://projectcapsule.dev/docs/resource-management/resourcepools/).

Alice claims 200m / 128Mi in `solar-dev`:

```yaml
apiVersion: capsule.clastix.io/v1beta2
kind: ResourcePoolClaim
metadata:
  name: dev-compute
  namespace: solar-dev
spec:
  pool: solar-compute
  claim:
    requests.cpu: 200m
    requests.memory: 128Mi
```

The controller writes a ResourceQuota named `capsule-pool-solar-compute`. A pod that asks for 1 CPU is rejected against that quota. A pod that asks for 100m is accepted. `solar-system` claims another 200m so the network client in that namespace can start.

## 6. Custom quota

`demo/manifests/05-custom-quota.yaml` counts ConfigMaps labeled `demo.example/counted=true` across solar, limit 2. [Custom quotas](https://projectcapsule.dev/docs/resource-management/customquotas/).

The first two are created, in different namespaces. The third is denied:

```text
creating resource exceeds limit for GlobalCustomQuota "solar-team-configmaps"
```

A ConfigMap without the label is not counted. The webhook is installed from `demo/values.yaml`. If that webhook is off, the object still reports usage and never denies.

## 7. Replication

`demo/manifests/06-replications.yaml` is a [GlobalTenantResource](https://projectcapsule.dev/docs/replications/global/). It copies a LimitRange into namespaces labeled `environment=prod` only. `solar-dev` does not get one. The object is protected: an owner cannot delete it. The template name is `{{tenant.name}}-prod-limits`, which becomes `solar-prod-limits`. [Templating](https://projectcapsule.dev/docs/operating/concepts/templating/).

`demo/manifests/10-tenant-resource.yaml` is a [TenantResource](https://projectcapsule.dev/docs/replications/tenant/) in `solar-system`. It renders a ConfigMap whose data contains the tenant name. The controller impersonates ServiceAccount `replicator`. The default ServiceAccount in `solar-system` cannot read ConfigMaps in `solar-dev`, and the first apply fails that way until alice binds `replicator` to `edit` in each solar namespace. That failure is the useful part: replication is not a back door. It runs as someone you granted.

Deleting `tenant-banner` as alice returns:

```text
resource tenant-banner is managed by a tenant capsule replication solar-banner/solar-system
```

Admin vs owner replication, impersonation of `replicator`, and `protect: true` are in [how replication works](replication.md).

## 8. Network isolation

`demo/manifests/07-network.yaml` follows the [networking guide](https://projectcapsule.dev/docs/operating/best-practices/networking/). For every tenant labeled `demo.example/isolate=true` it creates three NetworkPolicies:

- default deny ingress and egress
- allow ingress and egress to namespaces with the same `capsule.clastix.io/tenant` label
- allow DNS to pods labeled `k8s-app=kube-dns` in `kube-system`

KinD's kindnet enforces this. The lab starts `agnhost` in `solar-dev` and a client in `solar-system`. TCP to the server succeeds. The same TCP connection from `wind-a` times out. A policy that exists but is not enforced would have succeeded in both directions. [Network policies](https://kubernetes.io/docs/concepts/services-networking/network-policies/).

Native NetworkPolicies are additive. An owner who can create another NetworkPolicy can widen access. `protect: true` stops them editing the replicated objects. It does not stop a new allow-all policy. Production either removes that RBAC or uses a CNI policy the tenant cannot create. The Capsule page says this explicitly. Packet decision, DNS, and owner RBAC are in [how network policies work](network-policies.md).

## 9. Edge tenant: ingress, services, storage, scheduling class

`demo/manifests/08-edge-tenant.yaml` is a tenant whose only job is to show denials. Carol owns it. `preventDeletion: true` makes `kubectl delete tenant edge` fail with `tenant is protected and cannot be deleted`. [Administration](https://projectcapsule.dev/docs/tenants/administration/).

What Capsule rejected on this cluster:

| Request | Denial |
| --- | --- |
| Ingress host `app.wind.example.com` | not valid for the regex `^.*\.edge\.example\.com$` |
| Second Ingress on `app.edge.example.com` | `hostname ... is already used across the cluster` |
| Host `*.edge.example.com` | `Wildcard denied for tenant edge` |
| IngressClass `platform-nginx` | forbidden, label selector does not match |
| Service type NodePort, LoadBalancer, ExternalName | each type is forbidden for the tenant |
| `externalIPs: [192.0.2.10]` | external IPs are not allowed |
| StorageClass `platform-only` | forbidden |
| StorageClass `tenant-standard` | allowed |
| PriorityClass `platform-critical` | forbidden |
| RuntimeClass `platform-gvisor` | forbidden |
| `imagePullPolicy: IfNotPresent` | only `Always` is allowed |
| `docker.io/library/busybox` | registry not in the edge allow-list |

The field reference is [Enforcement](https://projectcapsule.dev/docs/tenants/enforcement/). Hostname collision is the one that saves two tenants from publishing the same host to one ingress controller. [Ingress](https://kubernetes.io/docs/concepts/services-networking/ingress/).

Several of these fields print a deprecation warning and point at [rules](https://projectcapsule.dev/docs/rules/). The webhook behavior above is what 0.15.2 enforces today. The denial matrix and hostname collision are in [how admission works](admission.md).

## 10. Node placement

`demo/manifests/09-node-tenant.yaml` sets `nodeSelector: {pool: tenant}`. Capsule annotates the namespace:

```text
scheduler.alpha.kubernetes.io/node-selector=pool=tenant
```

With PodNodeSelector enabled, the pause pod's `spec.nodeSelector.pool` is `tenant` and it lands on `capsule-worker`, which is the node the lab labels. The control plane is not labeled, so it is not a candidate. The annotation, the plugin, and what placement does not isolate are in [how node placement works](node-placement.md).

## 11. Cordon and a promoted ServiceAccount

```bash
kubectl patch tenant solar --type=merge -p '{"spec":{"cordoned":true}}'
```

Alice creating a ConfigMap is denied by `cordoning.validating.projectcapsule.dev`. Setting `cordoned` back to false allows the write. Use this for a freeze or an upgrade, not as a substitute for RBAC. [Cordoning](https://projectcapsule.dev/docs/tenants/administration/#cordoning).

Promotion is a label alice sets on a ServiceAccount inside the tenant:

```bash
kubectl --as alice --as-group projectcapsule.dev \
  -n solar-system label serviceaccount gitops owner.projectcapsule.dev/promote=true
```

The Tenant status then lists `system:serviceaccount:solar-system:gitops` as an owner, and that account can create namespaces. This is enabled by `allowServiceAccountPromotion` in the chart values. A real token for that ServiceAccount does not carry the group `projectcapsule.dev`. Add the ServiceAccount, or the group `system:serviceaccounts:solar-system`, to `CapsuleConfiguration.spec.users` before you depend on it outside of impersonation. [Permissions](https://projectcapsule.dev/docs/tenants/permissions/). Cordon, deletion protection, and promotion are in [how tenant operations work](tenant-operations.md).

## 12. Capsule Proxy

The proxy exists because of this error, which the lab reproduces with alice's client certificate against the API server:

```text
namespaces is forbidden: User "alice" cannot list resource "namespaces"
at the cluster scope
```

[Proxy](https://projectcapsule.dev/docs/proxy/). `scripts/create-user.sh` is the upstream CSR flow from [hack/create-user.sh](https://github.com/projectcapsule/capsule/blob/v0.15.2/hack/create-user.sh). The lab then points that kubeconfig at `https://127.0.0.1:9001` and trusts the proxy CA from the `capsule-proxy` secret.

Alice through the proxy sees only:

```text
solar-dev
solar-prod
solar-system
```

`wind-a` and `kube-system` are absent.

`demo/manifests/11-proxy.yaml` is a [GlobalProxySettings](https://projectcapsule.dev/docs/proxy/proxysettings/). It allows alice and bob to list StorageClasses and IngressClasses whose label is `env=tenant`. Through the proxy, alice sees `tenant-standard` and `tenant-nginx`, and does not see `platform-only`, `platform-nginx`, or the cluster default StorageClass. The same `kubectl get storageclass` against the API server is still `Forbidden`. The feature gate `ProxyClusterScoped=true` is set in `demo/values.yaml`.

Alice's owner `proxySettings` on the Tenant ask for the same two kinds. Owner proxy settings and GlobalProxySettings both apply only on the proxy path. They do not create ClusterRoleBindings.

For a UI or an SSO flow, stop here and read [Gangplank](https://projectcapsule.dev/docs/proxy/gangplank/) rather than handing out the CSR script. The proxy path, CA, and GlobalProxySettings are in [how Capsule Proxy works](capsule-proxy.md). Headlamp and Teleport are the impersonating apps on the [overview](https://projectcapsule.dev/docs/overview/) diagram. How they reach this proxy is in [Teleport and Headlamp impersonation](impersonating-apps.md).
