# Building real multi-tenancy on Kubernetes

A tenant is a customer, a team, or a product line that must not see, spend, schedule over, or break another tenant's workloads. Kubernetes does not have a Tenant object in the core API. The [namespace](https://kubernetes.io/docs/concepts/overview/working-with-objects/namespaces/) is a folder for names, quotas, and RBAC. It is not, by itself, a security boundary.

The Kubernetes documentation says this directly: [Multi-tenancy](https://kubernetes.io/docs/concepts/security/multi-tenancy/). Capsule's own overview is the operator-shaped answer to the same problem: [Overview](https://projectcapsule.dev/docs/overview/).

## Three ways people share a cluster

The Kubernetes blog post [Three tenancy models for Kubernetes](https://kubernetes.io/blog/2021/04/15/three-tenancy-models-for-kubernetes/) is still the cleanest split:

| Model | What the tenant gets | What it costs |
| --- | --- | --- |
| Namespace as a service | Namespaces on a shared cluster, with policy around them | You must build the policy. This is the Capsule shape. |
| Cluster as a service | A control plane per tenant | Strong isolation, many clusters to patch. [Cluster API](https://cluster-api.sigs.k8s.io/) and hosted control planes exist for this. |
| Control planes as a service | A virtual control plane, often with shared workers | [vCluster](https://www.vcluster.com/docs/vcluster) is the usual example. Tenants get their own API, CRDs, and controllers. |

Capsule is the first row. Use it when tenants are trusted enough to share a kernel and a CNI, and you want one cluster to operate. Move a tenant to its own cluster when they need a custom CRD, a privileged DaemonSet, a different Kubernetes version, or a regulator who will not accept a shared node.

[Hierarchical Namespace Controller](https://github.com/kubernetes-sigs/hierarchical-namespaces) is a different tool. It nests namespaces and copies RBAC down the tree. It does not admit pods, registries, or ingress hosts. Capsule and HNC solve different gaps. You rarely need both.

## What has to be true before a cluster is multi-tenant

Work down this list. Capsule covers the rows marked in the last column. The others are still your platform's job. Skipping one of them is how "multi-tenant" clusters leak.

| Control | Why it exists | Kubernetes primitive | Capsule's piece |
| --- | --- | --- | --- |
| Identity | Every request has a user or ServiceAccount | [Authentication](https://kubernetes.io/docs/reference/access-authn-authz/authentication/) | `CapsuleConfiguration.spec.users` decides who Capsule will even look at. [Configuration](https://projectcapsule.dev/docs/operating/setup/configuration/). [How tenants work](tenants-and-permissions.md). |
| Authorization | A team admin is not a cluster admin | [RBAC](https://kubernetes.io/docs/reference/access-authn-authz/rbac/) | Owners receive `admin` inside their namespaces, plus a provisioner role so they can create namespaces. They cannot `get` Tenants. [How tenants work](tenants-and-permissions.md). |
| Admission | RBAC cannot say "only these registries" | [Admission controllers](https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/) | Validating and mutating webhooks on namespaces, pods, services, ingresses, PVCs. [Rules](https://projectcapsule.dev/docs/rules/). [How admission works](admission.md). |
| Workload hardness | A tenant must not be root on the node | [Pod Security Admission](https://kubernetes.io/docs/concepts/security/pod-security-admission/) | This lab stamps `pod-security.kubernetes.io/enforce=baseline` onto tenant namespaces. Restricted is the production target once images are ready. |
| Network | Pods can talk to every pod by default | [NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/) | A `GlobalTenantResource` copies a default-deny policy into each tenant namespace. The CNI must enforce it. KinD's kindnet does. [How network policies work](network-policies.md). |
| Spend | One namespace quota is not a team budget | [ResourceQuota](https://kubernetes.io/docs/concepts/policy/resource-quotas/) | `GlobalResourceQuota` is one budget across namespaces. `ResourcePool` lets the team subdivide it. [How resource quotas work](resource-quotas.md). |
| Names | `kubectl get ns` lists the whole cluster or nothing | RBAC `list` is cluster-scoped | [Capsule Proxy](https://projectcapsule.dev/docs/proxy/) filters the list. It does not grant list on the real API server. UIs that impersonate users must call the proxy. [Teleport and Headlamp](impersonating-apps.md). |
| Data | Secrets and etcd are readable by the platform | Encryption at rest, separate etcd for hard isolation | Not Capsule. [Encrypting secret data at rest](https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/). |
| Nodes | Shared kernel, shared kubelet, shared image cache | Sandboxes, dedicated pools | `nodeSelector` plus the PodNodeSelector plugin pins a tenant to a pool. gVisor or Kata is a separate choice. [RuntimeClass](https://kubernetes.io/docs/concepts/containers/runtime-class/). [How node placement works](node-placement.md). |

A useful production write-up from the Capsule side is [Best practices](https://projectcapsule.dev/docs/operating/best-practices/) and the worked example [Tenants](https://projectcapsule.dev/docs/operating/best-practices/tenants/).

## How a request moves

```text
kubectl --as alice
        |
        v
API server authentication          who is alice?
        |
        v
RBAC                               can alice create a namespace at all?
        |
        v
Capsule webhook                    does the name start with solar-?
                                   is the environment label allowed?
                                   is the registry on the list?
                                   is the tenant cordoned?
        |
        v
Pod Security, ResourceQuota,       is the pod baseline?
LimitRanger, PodNodeSelector       does it fit the shared budget?
                                   does it land on pool=tenant?
```

RBAC runs before admission. That is why alice can be forbidden to `get` a namespace even when she is allowed to `create` one. `kubectl apply` and `kubectl label` GET first, so they fail for owners. `kubectl create` and `kubectl patch` match the verbs Capsule actually grants (`create` and `patch` on namespaces). The lab uses those verbs on purpose.

## What Capsule adds

The source of truth is a cluster-scoped [Tenant](https://projectcapsule.dev/docs/tenants/). The controller labels every namespace it accepts with `capsule.clastix.io/tenant=<name>` and writes RoleBindings for the owners. Webhooks reject the rest.

Owners are users, groups, or ServiceAccounts. Declare them on the Tenant, or create a [TenantOwner](https://projectcapsule.dev/docs/tenants/permissions/) and match it with labels. The second form is what you want when an identity provider owns group membership and you do not want to edit the Tenant for every person.

Two replication objects push resources down. The mechanism is in [how replication works](replication.md).

- [GlobalTenantResource](https://projectcapsule.dev/docs/replications/global/) is cluster-scoped. Platform admins use it for NetworkPolicies and LimitRanges. `{{tenant.name}}` is rendered per destination tenant.
- [TenantResource](https://projectcapsule.dev/docs/replications/tenant/) is namespace-scoped. The owner uses it. It impersonates a ServiceAccount that must already be allowed to write in the destination namespaces. The lab creates `replicator` for that reason.

Three quota objects, compared on [Resource management](https://projectcapsule.dev/docs/resource-management/):

| Object | Use it when |
| --- | --- |
| GlobalResourceQuota | Every selected namespace shares one hard ceiling. Creating a pod in solar-dev consumes the same `pods: 6` as a pod in solar-prod. |
| ResourcePool | The admin publishes capacity. Namespaces take a slice with a ResourcePoolClaim. Unclaimed namespaces stay at zero if `defaultsZero` is set. |
| GlobalCustomQuota | The thing you want to count is not a native quota key. The lab counts ConfigMaps with a label. The calculations webhook must be enabled or the object only reports usage. |

The [proxy](https://projectcapsule.dev/docs/proxy/) is optional and is the part people notice first. Kubernetes cannot express "list the namespaces I own" in RBAC. The proxy sits in front of the API, impersonates the caller, and returns the subset. `GlobalProxySettings` can add a label-filtered view of cluster-scoped objects such as StorageClasses. Those grants do not exist on the real API server. Alice gets `Forbidden` there and a three-namespace list on `https://127.0.0.1:9001`.

For production login, [Gangplank](https://projectcapsule.dev/docs/proxy/gangplank/) issues the kubeconfig. The lab uses the upstream certificate script instead, vendored as `scripts/create-user.sh`.

## A platform checklist

Do these in order. The lab demonstrates the Capsule rows. The others are links you still have to implement.

1. Pick the tenancy model per tenant. Shared cluster, virtual cluster, or dedicated cluster. Do not pick one model for every team.
2. Authenticate humans with OIDC. Put the group Capsule should honor in `CapsuleConfiguration.spec.users`. [Authentication](https://projectcapsule.dev/docs/operating/setup/authentication/).
3. Create one Tenant per team. Set `forceTenantPrefix` so names cannot collide. Set a namespace quota so a script cannot create thousands.
4. Enforce Pod Security. `baseline` in this lab, `restricted` when the images cooperate. [Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/).
5. Install a CNI that implements NetworkPolicy, then replicate a default-deny plus same-tenant allow. [Networking](https://projectcapsule.dev/docs/operating/best-practices/networking/). Test it. A policy object is not proof the CNI loaded it. The lab opens a TCP connection both ways.
6. Put a GlobalResourceQuota on the tenant and a ResourcePool where teams should self-allocate. Add LimitRanges so a container cannot land with no requests and escape the pool.
7. Allow-list registries, Ingress hosts, IngressClasses, StorageClasses, and Service types. An empty `externalIPs` list blocks a classic traffic-hijack. [Enforcement](https://projectcapsule.dev/docs/tenants/enforcement/).
8. Turn on hostname collision detection if more than one tenant publishes Ingress. The lab uses `hostnameCollisionScope: Cluster`.
9. Run the Capsule Proxy for every human kubeconfig and every UI that impersonates users. [Proxy setup](https://projectcapsule.dev/docs/proxy/setup/installation/). [Teleport and Headlamp](impersonating-apps.md).
10. Keep cluster-admin and the Capsule controller out of tenant break-glass paths. Cordon a tenant during a freeze. [Administration](https://projectcapsule.dev/docs/tenants/administration/).
11. Back up Tenants with the rest of etcd or with Velero. [Backup and restore](https://projectcapsule.dev/docs/operating/operations/backup-restore/).
12. Add policy for what Capsule does not see: image signatures, seccomp, AppArmor, and anything your CNI expresses better as a cluster-wide policy. [Kyverno](https://projectcapsule.dev/ecosystem/integrations/kyverno/) and [admission best practices](https://projectcapsule.dev/docs/operating/best-practices/admission-policies/) are the usual next layer.

## What this lab does not pretend to be

Shared nodes share a kernel. A container breakout is a cross-tenant breakout. NetworkPolicy does not stop a process that can talk on the host network. `hostNetwork`, `hostPath`, and privileged pods have to be rejected by Pod Security or an extra policy, which is why the namespaces in this lab enforce baseline.

The proxy is not an authorization system. Anyone who can reach the API server directly skips it. Lock the API server down to the proxy and to controllers, or accept that `kubectl get ns` against the API server stays `Forbidden` and that is the safe default.

Capsule 0.15 still accepts older Tenant fields such as `containerRegistries` and `serviceOptions`, and the API server prints a warning that they will move into [rules](https://projectcapsule.dev/docs/tenants/rules/). The lab uses rules for namespace labels and QoS, and the older fields where the enforcement guide still documents them. When you copy this into a long-lived cluster, follow the warning and the rules pages rather than freezing the deprecated shape.
