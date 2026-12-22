# How tenants, owners, and permissions work

A Capsule `Tenant` is a cluster-scoped object that groups namespaces for one team. The cluster administrator creates the Tenant. The owner creates namespaces after that. Capsule writes the labels and RoleBindings. Webhooks reject names, prefixes, and labels that do not match the Tenant.

This page is the mechanism. Labs 1 and 2 in [the walkthrough](walkthrough.md#1-tenant-owner-namespace) are the run. Official pages: [Tenants](https://projectcapsule.dev/docs/tenants/), [Namespaces](https://projectcapsule.dev/docs/tenants/namespaces/), [Permissions](https://projectcapsule.dev/docs/tenants/permissions/).

## Who Capsule will even look at

Capsule ignores identities that are not Capsule users. This install lists one group in `demo/values.yaml`:

```yaml
manager:
  options:
    users:
      - kind: Group
        name: projectcapsule.dev
```

Every lab command therefore carries that group:

```bash
kubectl --as alice --as-group projectcapsule.dev ...
```

A request as `alice` with no group is not a Capsule request. Namespace admission then treats alice like any other user who cannot create namespaces. A real cluster puts the same group on the OIDC token, or lists the user, or relies on `TenantOwner` aggregation (below). `--as` is only the lab stand-in. [Configuration](https://projectcapsule.dev/docs/operating/setup/configuration/), [Authentication](https://projectcapsule.dev/docs/operating/setup/authentication/).

`TenantOwner` objects are Capsule users by default (`aggregate` defaults to true). This lab still passes `projectcapsule.dev` so every persona matches the same CapsuleConfiguration.

## Tenant and TenantOwner

`demo/manifests/02-tenants.yaml` creates two teams:

| Tenant | Owner | Namespace quota | Prefix |
| --- | --- | --- | --- |
| `solar` | user `alice`, plus group `solar-devops` via label match | 3 | `solar-` |
| `wind` | user `bob` | 2 | `wind-` |

Owners can be declared on the Tenant (`spec.owners`) or as cluster-scoped `TenantOwner` objects. The lab uses both.

Three ways a `TenantOwner` attaches to solar:

1. **Named on the Tenant.** `spec.owners` lists user `alice`.
2. **Label match.** Solar's `permissions.matchOwners` selects `team=solar-devops`. The `TenantOwner` named `solar-devops` carries that label, so erin becomes an owner by presenting group `solar-devops`. The Tenant YAML does not name erin.
3. **Implicit tenant label.** A `TenantOwner` labeled `projectcapsule.dev/tenant: solar` belongs to solar even with an empty `matchOwners`. Alice's and bob's TenantOwner objects use that label.

`matchOwners` entries are ORed. Direct owners and matched TenantOwners merge into `status.owners`.

Owners do **not** get permission to edit the Tenant. Alice patching `tenant solar` is denied. Tenant objects stay with the cluster administrator.

## How a namespace joins a tenant

With `forceTenantPrefix: true`, Capsule assigns the namespace from the name. `solar-dev` belongs to solar. `development` is rejected:

```text
The Namespace name must start with 'solar-' when ForceTenantPrefix is enabled
```

Bob creating `solar-stolen` is rejected because bob owns wind, so his prefix is `wind-`. Prefixes stop two tenants from both claiming the name `prod`.

Without a forced prefix, the owner must set `capsule.clastix.io/tenant=<name>` on the Namespace. This lab forces the prefix on every Tenant.

On accept, Capsule:

- Sets ownerReference to the Tenant
- Labels the namespace `capsule.clastix.io/tenant=solar`
- Applies `namespaceOptions.additionalMetadata` (here, Pod Security `baseline` enforce, `restricted` warn/audit)
- Applies matching Tenant rules (solar requires label `environment`, default `dev`, allow-list `dev` / `test` / `prod`)
- Writes RoleBindings for owners and `additionalRoleBindings`
- Records the namespace on `Tenant.status`

A namespace cannot move to another tenant by an owner edit. Capsule resets the tenant label. Administrators can reassign a namespace by rewriting the ownerReference; that is an admin operation, not self-service.

`namespaceOptions.quota: 3` is a count of namespaces, not pods. After `solar-dev`, `solar-prod`, and `solar-system`, the next create returns `Cannot exceed Namespace quota`. Pod and CPU budgets are [resource quotas](resource-quotas.md).

## Why owners use create and patch

Namespace `get`, `list`, and `watch` are cluster-scoped. Capsule does not grant them. Owners receive:

- a ClusterRole that can `create` namespaces (the provisioner path)
- `capsule-namespace-deleter` so they can delete namespaces they own
- namespaced RoleBindings inside each tenant namespace

So alice can `create namespace solar-dev` and `patch` labels on it. `kubectl get ns solar-dev`, `kubectl apply`, and `kubectl label` all GET first and fail with `Forbidden` before the webhook runs. The lab uses `create` and `patch` on purpose. Listing namespaces is the [Capsule Proxy](capsule-proxy.md) job.

## RBAC inside the namespace

Capsule binds ClusterRoles into each solar namespace:

| Subject | Binding | What it can do |
| --- | --- | --- |
| `alice` | `admin`, `capsule-namespace-deleter` | Full namespaced admin, including NetworkPolicy write |
| group `solar-devops` | the same | Erin can create workloads and namespaces |
| `dave` | `view` from `additionalRoleBindings` | Read pods. Cannot create pods. Cannot create namespaces |

`admin` here is a RoleBinding of the cluster `admin` ClusterRole. It does not include cluster-scoped reads. Alice still cannot `list nodes` or `get tenants`.

Default owner roles are `admin` and `capsule-namespace-deleter`. You can replace them with a narrower ClusterRole. Namespace create still works for Capsule users; ownership is what authorizes create, not the namespaced `admin` binding.

`additionalRoleBindings` is how a teammate gets access without becoming an owner. Dave is the lab example. For dave to **see** `solar-dev` in `kubectl get ns` through the proxy, the proxy RoleBinding reflector must be on. This install sets `roleBindingReflector: true`. [Reflection](https://projectcapsule.dev/docs/proxy/reflection/).

## What to inspect

```bash
kubectl get tenant solar -o yaml
kubectl get tenantowner
kubectl get ns solar-dev --show-labels
kubectl -n solar-dev get rolebinding
kubectl --as alice --as-group projectcapsule.dev auth can-i create namespaces
kubectl --as dave --as-group projectcapsule.dev auth can-i create pods -n solar-dev
```

`status.owners` is the effective owner list after TenantOwners, matches, and ServiceAccount promotion. `status.size` is the namespace count the quota check uses.

## Limits

Capsule users who are not owners cannot create namespaces. Owners cannot read the Tenant. Cross-tenant namespace names are blocked only when prefixes or tenant labels are enforced. Give every production Tenant `forceTenantPrefix: true`.

Related local docs: [admission](admission.md), [Capsule Proxy](capsule-proxy.md), [tenant operations](tenant-operations.md).
