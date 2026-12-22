# How Capsule replication works

Owners create namespaces. They should not have to copy the same LimitRange, pull Secret, or NetworkPolicy into each one. Capsule replication writes those objects into every matching namespace, including namespaces created later, and can protect the copies from owner edits.

This page is the mechanism. Lab 7 in [the walkthrough](walkthrough.md#7-replication) is the run. NetworkPolicy replication is also covered in [network policies](network-policies.md). Official pages: [Replications](https://projectcapsule.dev/docs/replications/), [GlobalTenantResource](https://projectcapsule.dev/docs/replications/global/), [TenantResource](https://projectcapsule.dev/docs/replications/tenant/), [Managed resources](https://projectcapsule.dev/docs/operating/concepts/managed-resources/).

## Two objects, two personas

| Object | Scope | Who creates it | This lab |
| --- | --- | --- | --- |
| `GlobalTenantResource` | Cluster | Platform admin | `prod-limitrange` copies a LimitRange into `environment=prod` namespaces of every tenant. `tenant-network-baseline` copies NetworkPolicies. |
| `TenantResource` | One namespace of one tenant | Tenant owner | `solar-banner` in `solar-system` copies a ConfigMap into every solar namespace. |

Both render Go templates (`{{tenant.name}}`, `{{namespace}}`), resync on `resyncPeriod` (60s in the lab), and apply with server-side apply. A dedicated replications controller does the writes.

## GlobalTenantResource: admin baseline

`demo/manifests/06-replications.yaml`:

```yaml
apiVersion: capsule.clastix.io/v1beta2
kind: GlobalTenantResource
metadata:
  name: prod-limitrange
spec:
  scope: Namespace
  resyncPeriod: 60s
  tenantSelector: {}
  resources:
    - namespaceSelector:
        matchLabels:
          environment: prod
      policy:
        creation: Owner
        protect: true
        deletion: Remove
      rawItems:
        - apiVersion: v1
          kind: LimitRange
          metadata:
            name: "{{tenant.name}}-prod-limits"
```

`tenantSelector: {}` selects every Tenant. `namespaceSelector` then keeps only namespaces labeled `environment=prod`. `solar-prod` gets `solar-prod-limits`. `solar-dev` does not. Wind's prod namespaces would get `wind-prod-limits` from the same object.

`scope: Namespace` means one rendered object per destination namespace. `scope: Tenant` writes once per tenant, which is how cluster-scoped policies are usually emitted.

By default a GlobalTenantResource runs as the Capsule controller ServiceAccount, which is highly privileged. Production should set `spec.serviceAccount` to a dedicated account that can write only the kinds being replicated.

## TenantResource: owner distribution

`demo/manifests/10-tenant-resource.yaml` lives in `solar-system`. Alice can create it because `demo/values.yaml` aggregates TenantResource RBAC onto `admin`.

```yaml
spec:
  serviceAccount:
    name: replicator
  resources:
    - policy:
        creation: Owner
        protect: true
        deletion: Remove
      rawItems:
        - apiVersion: v1
          kind: ConfigMap
          metadata:
            name: tenant-banner
          data:
            tenant: "{{tenant.name}}"
```

A TenantResource may only write namespaced objects inside **its own** tenant. It cannot push a ConfigMap into `wind-a`.

Replication impersonates a ServiceAccount in the TenantResource namespace. The default is `default` in that namespace. The lab sets `replicator`. That account starts with no rights in `solar-dev`. The first apply fails until alice binds `replicator` to `edit` in each solar namespace. That failure is the useful part: TenantResource is not a back door. It runs as someone the owner already granted.

```bash
kubectl -n solar-system get tenantresource solar-banner -o jsonpath='{.status.serviceAccount}'
```

## Policy on each replica

| Field | Lab value | Effect |
| --- | --- | --- |
| `creation: Owner` | yes | Capsule creates the object. An unrelated object with the same name is an ownership conflict. |
| `protect: true` | yes | Capsule admission rejects owner updates and deletes of the replica. |
| `deletion: Remove` | yes | Removing the replication, or taking a namespace out of the selector, deletes the replica. |
| `force` | default false | Capsule does not steal fields owned by another field manager. |

Alice deleting `tenant-banner` in `solar-dev` returns:

```text
resource tenant-banner is managed by a tenant capsule replication solar-banner/solar-system
```

Protection covers the replicated object. It does not stop the owner from creating a **different** object beside it. That is why NetworkPolicy `protect: true` is not a hard tenant boundary: alice can still add `allow-all`.

`creation: Merge` adopts an existing object and manages the rendered fields. Use it when the object already exists. `deletion: Orphan` leaves copies behind when replication stops.

## Templates and selectors

`{{tenant.name}}` is rendered per destination tenant. `{{namespace}}` is the destination namespace name. Templates run before apply. A broken template shows up on the replication status, not as a silent skip.

Selectors are label selectors on Tenant objects (GlobalTenantResource) and on destination namespaces. Capsule's `capsule.clastix.io/tenant` label is the usual tenant membership key. The lab's LimitRange uses `environment=prod`, which solar's namespace rule defaults and allow-lists.

When alice later creates another prod namespace, the next reconcile copies the LimitRange into it. She does not apply the LimitRange herself.

## LimitRange and quotas

The prod LimitRange sets default, defaultRequest, min, and max for containers. It fills missing requests so a pod is less likely to land as BestEffort. It is not a tenant budget. [Resource quotas](resource-quotas.md) cap usage. The QoS lab deletes this LimitRange first so BestEffort pods stay BestEffort.

## What to inspect

```bash
kubectl get globaltenantresource prod-limitrange -o yaml
kubectl -n solar-prod get limitrange solar-prod-limits
kubectl -n solar-dev get limitrange
kubectl -n solar-system get tenantresource solar-banner -o yaml
kubectl -n solar-dev get configmap tenant-banner -o yaml
```

`.status.processedItems` lists each destination and whether apply succeeded. `.status.serviceAccount` is the identity that wrote them. Tracking labels include `projectcapsule.dev/managed-by=replications`.

## Limits

Replication copies objects. It does not enforce NetworkPolicy (the CNI does) and it does not grant the owner new RBAC in other tenants. A GlobalTenantResource that selects every tenant will write into wind as well as solar; use `tenantSelector` when a baseline is not global.

Related local docs: [network policies](network-policies.md), [admission](admission.md), [tenants and permissions](tenants-and-permissions.md).
