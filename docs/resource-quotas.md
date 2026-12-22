# How resource quotas work with Capsule

A Kubernetes `ResourceQuota` is namespaced. Copying `pods: "6"` into `solar-dev` and `solar-prod` allows six pods in **each** namespace, twelve in the tenant. Capsule's quota objects exist so a team can share one budget, claim a slice of a pool, or count objects native quota does not count.

This page is the mechanism. Labs 4, 5, and 6 in [the walkthrough](walkthrough.md#4-one-budget-for-the-whole-tenant) are the runs. Official pages: [Resource management](https://projectcapsule.dev/docs/resource-management/), [GlobalResourceQuota](https://projectcapsule.dev/docs/resource-management/globalresourcequota/), [Resource pools](https://projectcapsule.dev/docs/resource-management/resourcepools/), [Custom quotas](https://projectcapsule.dev/docs/resource-management/customquotas/). Native accounting is [ResourceQuota](https://kubernetes.io/docs/concepts/policy/resource-quotas/).

## Four different ceilings in this lab

| Ceiling | Object | Scope | What the lab sets |
| --- | --- | --- | --- |
| Namespace count | `Tenant.spec.namespaceOptions.quota` | One tenant | solar may own 3 namespaces. The fourth create returns `Cannot exceed Namespace quota`. |
| Shared object budget | `GlobalResourceQuota` | Selected namespaces | `solar-objects` allows 6 pods, 8 services, 20 ConfigMaps across every namespace labeled `capsule.clastix.io/tenant=solar`. |
| Claimed compute | `ResourcePool` + `ResourcePoolClaim` | Pool, then one namespace | Admin publishes 500m CPU and 256Mi. Namespaces labeled `demo.example/pool=claim` start at zero until they claim. |
| Labeled object count | `GlobalCustomQuota` | Selected namespaces | At most 2 ConfigMaps labeled `demo.example/counted=true` across solar. |

These stack. A pod in `solar-dev` must fit the ResourcePool claim **and** the GlobalResourceQuota pod count. A ConfigMap with the counted label must fit GlobalCustomQuota **and** `count/configmaps` on the GlobalResourceQuota.

Older Capsule releases copied `Tenant.spec.resourceQuotas` into each namespace, with an optional `scope: Tenant` that rewrote usage annotations. That API is deprecated in favor of rules quotas and the objects above. This lab does not set `spec.resourceQuotas`.

## Namespace quota

`namespaceOptions.quota: 3` on tenant `solar` is a Capsule admission check on namespace **create**. It counts namespaces already labeled for that tenant. It does not limit pods or CPU. After `solar-dev`, `solar-prod`, and `solar-system` exist, the next create fails even if the cluster has spare capacity.

`forceTenantPrefix` is a separate check: the name must start with `solar-`. Bob cannot create `solar-stolen` because his tenant is `wind`.

## GlobalResourceQuota: one budget, many namespaces

`demo/manifests/03-quotas.yaml`:

```yaml
apiVersion: capsule.clastix.io/v1beta2
kind: GlobalResourceQuota
metadata:
  name: solar-objects
spec:
  namespaceSelectors:
    - matchLabels:
        capsule.clastix.io/tenant: solar
  quota:
    hard:
      pods: "6"
      services: "8"
      count/configmaps: "20"
```

`GlobalResourceQuota` is cluster-scoped. `spec.quota` is a native `ResourceQuotaSpec`: the same resource names, scopes, and object-count syntax Kubernetes already uses. Selectors inside one entry are ANDed. Multiple `namespaceSelectors` entries are ORed. Capsule labels tenant namespaces with `capsule.clastix.io/tenant`, which is the selector this lab uses.

On reconcile, Capsule:

1. Selects matching namespaces. Terminating namespaces are skipped.
2. Writes a managed native `ResourceQuota` into each selected namespace, labeled `projectcapsule.dev/global-resource-quota=solar-objects`. Those objects are for Kubernetes-compatible status. Do not edit them.
3. Maintains a `QuantityLedger` in `capsule-system` that serializes admission across namespaces.

A validating webhook then runs on namespaced create and update:

1. Find every `GlobalResourceQuota` whose selector matches the request namespace.
2. Compute the usage the request would add.
3. Atomically reserve that delta on the ledger.
4. Deny if observed usage plus active reservations would exceed any hard limit.
5. Later, drop the reservation when native `ResourceQuota.status.used` catches up.

Native quota status is eventually consistent. Two pods created at the same time in `solar-dev` and `solar-prod` could both read "5 used, hard 6" and both succeed if admission only read status. The ledger is what makes the sixth and seventh concurrent creates safe: only one reservation can take the last slot.

The lab fills the budget with three Guaranteed pods in `solar-prod` and three small pods in `solar-dev`. The seventh pod, in `solar-prod`, is denied:

```text
resource exceeds GlobalResourceQuota "solar-objects":
pods (requested=1, current=6, projected=7, hard=6, exceededBy=1)
```

`current` includes in-flight reservations, so it can sit above `status.total.used` for a short time.

### Reservations and the two-minute window

If a later plugin rejects the object after Capsule reserved quota, the reservation stays until it expires, about **two minutes**. The lab deletes and recreates `solar-objects` after the denial so later pods are not blocked by that leftover reservation. On a busy cluster, size the budget with that window in mind, or wait for the reservation to expire.

Admission fails closed while a matching quota is not Ready. The chart sets the webhook `failurePolicy: Fail`. Dry-run requests are evaluated and do not persist reservations.

Hard limits can be raised. A hard value cannot be lowered below current usage, and a resource name cannot be removed while usage or reservations for it are non-zero.

By default the webhook only sees namespaces that belong to a Tenant. Using `GlobalResourceQuota` on a namespace with no `capsule.clastix.io/tenant` label requires widening the webhook namespace selector. The official page describes that as protection against turning the webhook into a cluster-wide DoS target.

### What to inspect

```bash
kubectl get globalresourcequota solar-objects -o yaml
kubectl get resourcequotas -A -l projectcapsule.dev/global-resource-quota=solar-objects
kubectl get quantityledgers -n capsule-system -l projectcapsule.dev/global-resource-quota=solar-objects
```

`status.total` is aggregate hard, used, and available. `status.namespaceUsage` is per namespace. Prometheus metrics use the prefix `capsule_global_resource_quota_`.

## ResourcePool: the admin publishes capacity, the tenant claims it

GlobalResourceQuota is a shared ceiling on **actual usage**. ResourcePool is a different split: the administrator publishes how much capacity exists, and each namespace takes a slice with a `ResourcePoolClaim`. Unclaimed capacity stays in the pool. Workloads in a namespace are then limited by the native ResourceQuota the claim controller writes.

`demo/manifests/04-resource-pool.yaml`:

```yaml
apiVersion: capsule.clastix.io/v1beta2
kind: ResourcePool
metadata:
  name: solar-compute
spec:
  config:
    defaultsZero: true
  selectors:
    - matchLabels:
        capsule.clastix.io/tenant: solar
        demo.example/pool: claim
  quota:
    hard:
      requests.cpu: "500m"
      requests.memory: 256Mi
```

`defaultsZero: true` means a selected namespace starts with a zero quota until a claim lands. The selector also requires `demo.example/pool=claim`, so `solar-prod` stays outside the pool. That is deliberate: the QoS and GlobalResourceQuota labs can run Guaranteed pause pods in `solar-prod` without first claiming CPU.

Alice labels `solar-dev` and `solar-system`, then claims:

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

The controller adds that claim to the pool's allocated total and writes a ResourceQuota named `capsule-pool-solar-compute` in `solar-dev`. A second claim in `solar-system` takes another 200m / 128Mi. Together they fit in 500m / 256Mi. A claim that would oversubscribe the pool is rejected, or stays unusable.

After the claim, a pod in `solar-dev` that requests 1 CPU is denied by the namespaced ResourceQuota. A pod that requests 100m is admitted. Native ResourceQuota admission is what rejects the pod; Capsule's job was to size that quota from the claim.

Owners need RBAC to create `ResourcePoolClaim`. This lab sets `rbac.resourcepoolclaims` in `demo/values.yaml` so the namespaced admin role includes that verb.

If several ResourcePools select the same namespace and set the same resource, Kubernetes applies the **lowest** hard value. Claims from different pools do not add past that minimum.

## GlobalCustomQuota: count what ResourceQuota does not

Native ResourceQuota counts well-known resources and `count/<resource>`. It does not count "ConfigMaps with this label" or a quantity extracted from a CRD field. Custom quotas do that.

`demo/manifests/05-custom-quota.yaml` counts ConfigMaps labeled `demo.example/counted=true` across solar, limit 2:

```yaml
apiVersion: capsule.clastix.io/v1beta2
kind: GlobalCustomQuota
metadata:
  name: solar-team-configmaps
spec:
  limit: 2
  namespaceSelectors:
    - matchLabels:
        capsule.clastix.io/tenant: solar
  sources:
    - apiVersion: v1
      kind: ConfigMap
      op: count
      selectors:
        - matchLabels:
            demo.example/counted: "true"
```

`CustomQuota` is namespaced. `GlobalCustomQuota` aggregates across selected namespaces, which is what a tenant budget needs.

The calculations webhook must be enabled or the object **reports usage and never denies**. This lab turns it on in `demo/values.yaml` (`webhooks.hooks.calculations.enabled: true`) for ConfigMaps and pods in namespaces that carry `capsule.clastix.io/tenant`.

The lab creates two labeled ConfigMaps in different solar namespaces. The third is denied:

```text
creating resource exceeds limit for GlobalCustomQuota "solar-team-configmaps"
```

A ConfigMap without `demo.example/counted=true` is ignored by this quota. It still counts against `count/configmaps: "20"` on `solar-objects` if that GlobalResourceQuota is present.

Custom quota sources can `add`, `sub`, or `count`, filter with label and field selectors, and read quantities with JSONPath. Use that when the limit is not a native ResourceQuota key. Prefer GlobalResourceQuota when the limit **is** a native key: CPU, memory, storage, pod count.

## LimitRange is the companion, not a quota

A quota that tracks `requests.cpu` rejects pods that omit requests, or it charges defaults if a LimitRange supplies them. Lab 7 replicates a LimitRange into namespaces labeled `environment=prod` (`solar-prod-limits`). That object sets default, defaultRequest, min, and max for containers. It does not cap the tenant. The GlobalResourceQuota and the ResourcePool do.

Without a LimitRange, a BestEffort pod can land with no CPU request and consume node capacity the quota never reserved. Solar's prod rule already requires Guaranteed QoS, which forces requests to equal limits. Dev namespaces in this lab do not have that QoS rule.

## How the ceilings interact on one create

```text
alice creates a Pod in solar-dev
        |
        v
RBAC                         is alice allowed to create pods here?
        |
        v
Capsule workload rules       registry, QoS, pull policy, ...
        |
        v
GlobalCustomQuota webhook    only if this request is a counted kind
        |
        v
GlobalResourceQuota webhook  reserve pods / cpu / ... on the shared ledger
        |
        v
Native ResourceQuota         ResourcePool claim quota, plus any other quota in the namespace
        |
        v
LimitRanger, PSA, scheduler
```

A denial at any step stops the create. A GlobalResourceQuota denial can leave a reservation even when a later check would also have failed. That is the two-minute window above.

## Deprecated Tenant resourceQuotas

`Tenant.spec.resourceQuotas` still exists on 0.15 and prints a deprecation warning. With `scope: Namespace` it copied the same hard limits into every tenant namespace, which multiplies the budget by namespace count. With `scope: Tenant` it tried to keep one aggregate by rewriting usage. New clusters should use `GlobalResourceQuota` for a shared native budget, `ResourcePool` for delegated claims, and `GlobalCustomQuota` for custom counts. [Tenant quotas](https://projectcapsule.dev/docs/tenants/quotas/).

## Limits that stay with the platform

Quotas cap declared requests, limits, and object counts. They do not cap actual CPU a BestEffort pod uses on a node, and they do not stop a tenant from filling etcd with objects the quota does not count. Pair quotas with LimitRanges, Pod Security, and a ResourcePool or GlobalResourceQuota that includes the resources you care about.

Owners with namespace `admin` can read ResourceQuota in their namespaces. They cannot edit the cluster-scoped `GlobalResourceQuota` or `ResourcePool`. They can create `ResourcePoolClaim` objects only because this lab aggregated that permission onto `admin`.

Related local docs: [admission](admission.md), [replication](replication.md), [network policies](network-policies.md), [feature walkthrough](walkthrough.md).
