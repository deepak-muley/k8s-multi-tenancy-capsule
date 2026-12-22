# How tenant cordon, deletion protection, and ServiceAccount promotion work

Day-2 controls on a Tenant: freeze writes, stop accidental Tenant deletion, and let an owner promote a ServiceAccount to owner so GitOps can create namespaces.

This page is the mechanism. Lab 11 in [the walkthrough](walkthrough.md#11-cordon-and-a-promoted-serviceaccount) is the run. Deletion protection is also exercised in lab 9 on tenant `edge`. Official page: [Administration](https://projectcapsule.dev/docs/tenants/administration/). Promotion: [Permissions](https://projectcapsule.dev/docs/tenants/permissions/).

## Cordon

```bash
kubectl patch tenant solar --type=merge -p '{"spec":{"cordoned":true}}'
```

The cordoning webhook then rejects Capsule-user writes in solar namespaces. Lab 11 shows alice creating a ConfigMap in `solar-dev` denied by `cordoning.validating.projectcapsule.dev`. Setting `cordoned` back to false allows the write.

Default behavior: `CREATE`, `UPDATE`, and `DELETE` by Capsule users are dropped. Subresource updates such as `status`, and Events, still proceed. Chart values can allow specific operations, for example pod deletes during a drain, by editing the cordoning webhook match conditions.

Cordon is a freeze, not RBAC. Alice is still `admin` in `solar-dev`. The webhook refuses the write while the Tenant is cordoned. Cluster administrators and non-Capsule users are outside this check, which is what you want during an upgrade: the platform can still work, tenants cannot.

A single namespace can also be cordoned with label `projectcapsule.dev/cordoned=true`. If the **Tenant** is cordoned, every namespace in it is cordoned, and uncordoning one namespace is not enough.

`kubectl get tenant` shows state `Cordoned` while the flag is set.

Use cordon for a production freeze, an incident, or a control-plane upgrade. Do not use it as the only way to stop a tenant; remove or narrow RBAC if the identity itself should lose access.

## Deletion protection

```yaml
spec:
  preventDeletion: true
```

Tenant `edge` sets this. `kubectl delete tenant edge` fails with `tenant is protected and cannot be deleted`. The Tenant stays. Namespaces stay.

This protects the Tenant object from a mistaken `kubectl delete`. It does not stop an owner from deleting a namespace inside the tenant (owners have `capsule-namespace-deleter`). It does not stop a cluster administrator from setting `preventDeletion: false` and then deleting.

Deleting an unprotected Tenant deletes its namespaces, because those namespaces have an ownerReference to the Tenant. Treat Tenant delete as a tenant-wide destroy.

## ServiceAccount promotion

GitOps in a tenant often runs as a ServiceAccount. That account needs to create namespaces without a human owner online. Capsule can promote a ServiceAccount that lives **inside** the tenant.

This install enables it:

```yaml
manager:
  options:
    allowServiceAccountPromotion: true
```

Alice creates ServiceAccount `gitops` in `solar-system` and labels it:

```bash
kubectl --as alice --as-group projectcapsule.dev \
  -n solar-system label serviceaccount gitops owner.projectcapsule.dev/promote=true
```

Only the value `true` triggers promotion. Capsule then lists `system:serviceaccount:solar-system:gitops` on `Tenant.status.owners`, and that account can create namespaces.

The lab checks that with impersonation **and** `--as-group=projectcapsule.dev`. A real token for that ServiceAccount does not carry `projectcapsule.dev`. Capsule ignores identities it does not recognize. Before you depend on the promoted account outside impersonation, add one of these to `CapsuleConfiguration.spec.users`:

- the ServiceAccount user name `system:serviceaccount:solar-system:gitops`
- the group `system:serviceaccounts:solar-system`

`TenantOwner` aggregation can also mark a ServiceAccount as a Capsule user if you create a TenantOwner for it. Promotion alone is not enough on this install's CapsuleConfiguration.

The owner who promotes must already be a tenant owner. A view-only user cannot promote. Remove the label to demote, then confirm `status.owners`.

## What to inspect

```bash
kubectl get tenant solar
kubectl get tenant solar -o jsonpath='{.spec.cordoned}{" "}{.spec.preventDeletion}{"\n"}'
kubectl get tenant solar -o jsonpath='{.status.owners}' | jq
kubectl -n solar-system get serviceaccount gitops --show-labels
kubectl get capsuleconfiguration default -o jsonpath='{.status.users}' | jq
```

## Limits

Cordon does not freeze the platform. Deletion protection does not freeze namespaces. Promotion does not add the ServiceAccount to CapsuleConfiguration. Each control covers one operational hole; none of them replaces identity, RBAC, or admission.

Related local docs: [tenants and permissions](tenants-and-permissions.md), [Capsule Proxy](capsule-proxy.md).
