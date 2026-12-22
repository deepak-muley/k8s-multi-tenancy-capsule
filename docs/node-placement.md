# How node placement works with Capsule

A Tenant can pin its pods to a node pool. Capsule writes a namespace annotation. The Kubernetes `PodNodeSelector` admission plugin copies that annotation onto each new pod as `spec.nodeSelector`. The scheduler then places the pod only on matching nodes.

This page is the mechanism. Lab 10 in [the walkthrough](walkthrough.md#10-node-placement) is the run. Official field: [Tenant nodeSelector](https://projectcapsule.dev/docs/tenants/enforcement/#nodeselector). Plugin: [PodNodeSelector](https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/#podnodeselector).

## What Capsule writes

`demo/manifests/09-node-tenant.yaml` defines tenant `placed`, owner `nina`:

```yaml
spec:
  nodeSelector:
    pool: tenant
```

When nina creates `placed-apps`, Capsule annotates the namespace:

```text
scheduler.alpha.kubernetes.io/node-selector=pool=tenant
```

Capsule does not set `spec.nodeSelector` on existing pods. It does not taint nodes. It does not install the admission plugin.

## What the plugin does

If `PodNodeSelector` is enabled on the API server, creating a pod in `placed-apps` merges the namespace annotation into the pod. Lab 10 then sees:

```text
spec.nodeSelector.pool = tenant
spec.nodeName = capsule-worker
```

The lab labels `capsule-worker` with `pool=tenant`. The control plane is unlabeled, so it is not a candidate.

If the plugin is off, Capsule still writes the annotation and the pod schedules anywhere. `kubectl get ns` looks correct. Placement is not. Many clusters leave this plugin disabled. This lab enables it on the KinD control plane in `demo/kind.yaml`:

```text
enable-admission-plugins: NodeRestriction,PodNodeSelector
```

Lab 10 also patches the API server if the plugin is missing. Confirm the flag on the running API server before trusting placement.

## What this is not

| Control | Isolates |
| --- | --- |
| `nodeSelector` + PodNodeSelector | Scheduler placement onto labeled nodes |
| Taints and tolerations | Stops unlabeled pods from landing on the pool. Capsule does not add these. |
| Dedicated nodes / separate cluster | Stronger than a label. Shared kernel remains until the tenant has its own nodes or cluster. |
| RuntimeClass (gVisor, Kata) | Sandbox. Lab 9 only allow-lists RuntimeClass names. |
| NetworkPolicy | Packets, not placement |

A tenant pinned to `pool=tenant` still shares the kernel with any other tenant scheduled onto the same nodes. Two tenants can share one pool. For a dedicated pool, label only that tenant's nodes and taint them, and give the tenant a matching toleration through policy you control.

Owners with namespace `admin` can set `spec.nodeSelector` on a pod. PodNodeSelector merges with the namespace annotation; a conflicting key is rejected by the plugin when it is enabled. Without the plugin, the owner can schedule anywhere the default scheduler allows.

## What to inspect

```bash
kubectl get tenant placed -o jsonpath='{.spec.nodeSelector}'
kubectl get ns placed-apps -o jsonpath='{.metadata.annotations}'
kubectl -n placed-apps get pod pinned -o jsonpath='{.spec.nodeSelector}{" "}{.spec.nodeName}'
kubectl get nodes --show-labels
```

Confirm the API server flag, not only the Tenant field:

```bash
# on the KinD control plane container
grep enable-admission-plugins /etc/kubernetes/manifests/kube-apiserver.yaml
```

## Limits

Placement is a scheduling hint enforced at admission. It is not a security boundary against a privileged pod or a node SSH. Combine it with Pod Security, and with dedicated nodes when the tenant must not share a kernel.

Related local docs: [admission](admission.md), [building multi-tenancy](building-multi-tenancy.md).
