# How Capsule admission works

RBAC answers "may alice create a pod in `solar-prod`?" Admission answers "is this pod allowed in this tenant?" Capsule's webhooks sit on that second question: namespace names and labels, QoS, registries, Ingress hosts, Service types, StorageClasses, and similar fields.

This page is the mechanism. Labs 3 and 9 in [the walkthrough](walkthrough.md#3-workload-rules) are the runs. Official pages: [Rules](https://projectcapsule.dev/docs/tenants/rules/), [Workload enforcement](https://projectcapsule.dev/docs/rules/enforcement/workloads/), [Enforcement](https://projectcapsule.dev/docs/tenants/enforcement/).

## Where admission sits

```text
request as alice
    -> API authentication
    -> RBAC
    -> Capsule validating / mutating webhooks
    -> Pod Security, ResourceQuota, LimitRanger, PodNodeSelector
    -> etcd
```

RBAC runs first. That is why alice can be `Forbidden` to `get` a namespace even when Capsule would accept a `create`. A denied webhook never reaches quota. A quota denial can still leave a [GlobalResourceQuota reservation](resource-quotas.md).

Capsule webhooks only consider namespaces that belong to a Tenant, and only for Capsule users. Platform namespaces such as `kube-system` are outside this path.

## Two APIs on Capsule 0.15.2

This lab uses both shapes that 0.15.2 still accepts.

| Shape | Where | Used in this lab for |
| --- | --- | --- |
| `Tenant.spec.rules[]` | Current API | Namespace label `environment`, prod-only `Guaranteed` QoS |
| Legacy Tenant fields | Deprecated, still enforced | `containerRegistries`, `serviceOptions`, `ingressOptions`, `storageClasses`, `priorityClasses`, `runtimeClasses`, `imagePullPolicies`, `nodeSelector` |

The API server prints a deprecation warning for the legacy fields and points at rules. The webhook behavior in the walkthrough is what 0.15.2 enforces today. A long-lived cluster should follow the [rules](https://projectcapsule.dev/docs/rules/) pages rather than freeze the old fields.

Rules can select namespaces by label. Solar's second rule applies only when `environment=prod`. Edge tenant `edge` uses the older fields because lab 9 is a denial matrix, not a rules tutorial.

## Namespace rules on solar

Solar's first rule:

```yaml
rules:
  - enforce:
      action: allow
      metadata:
        - apiGroups: ["v1"]
          kinds: ["Namespace"]
          labels:
            environment:
              required: true
              default: "dev"
              values:
                - exact: [dev, test, prod]
```

Creating `solar-dev` with no label gets `environment=dev`. Patching `environment=staging` is rejected. `environment=test` is accepted. The label is what later rules and the prod LimitRange select on. Owners who can patch namespaces can change `environment` only inside that allow-list.

## Workload rules

Solar's second rule requires `Guaranteed` QoS in prod namespaces. A pod with no requests is BestEffort and is denied:

```text
QoS class "BestEffort" at status.qosClass is not allowed.
Allowed QoS classes: Guaranteed
```

The same pod with requests equal to limits is admitted. QoS is computed by Kubernetes from requests and limits; Capsule checks `status.qosClass` at admission.

The lab deletes the prod LimitRange before this check. LimitRange defaults would fill missing requests and hide the QoS rule.

Registries on solar use the legacy field:

```yaml
containerRegistries:
  allowed:
    - docker.io
    - registry.k8s.io
```

A pod that names `quay.io/...` is denied. Images must be fully qualified. `pause:3.10` would not match `registry.k8s.io`. The rules replacement is `enforce.workloads.registries`.

## Pod Security is a label Capsule stamps

Solar and wind set:

```yaml
namespaceOptions:
  additionalMetadata:
    labels:
      pod-security.kubernetes.io/enforce: baseline
      pod-security.kubernetes.io/warn: restricted
```

Capsule copies those labels onto every accepted namespace. [Pod Security Admission](https://kubernetes.io/docs/concepts/security/pod-security-admission/) then rejects privileged pods, `hostNetwork`, and most `hostPath` use. Capsule is not the PSA controller. Restricted is the production target once images cooperate.

NetworkPolicy does not stop a host-network pod. PSA is the control that keeps tenant pods off the node network.

## Edge tenant: the denial matrix

Tenant `edge` exists so solar can run workloads without fighting Ingress and Service denials. Carol owns it. `demo/manifests/08-edge-tenant.yaml` sets hostname, class, Service, storage, priority, runtime, pull-policy, and registry limits. Platform objects live in `demo/manifests/01-platform.yaml` with label `env=tenant` or `env=platform`.

What 0.15.2 rejected on this cluster:

| Request | Why it failed |
| --- | --- |
| Ingress host `app.wind.example.com` | Does not match `^.*\.edge\.example\.com$` |
| Second Ingress on `app.edge.example.com` | `hostnameCollisionScope: Cluster` |
| Host `*.edge.example.com` | Wildcards disabled |
| IngressClass `platform-nginx` | Label selector wants `env=tenant` |
| Service NodePort, LoadBalancer, ExternalName | Type not allowed |
| `externalIPs: [192.0.2.10]` | Empty allow-list |
| StorageClass `platform-only` | Label selector wants `env=tenant` |
| PriorityClass `platform-critical` | Same |
| RuntimeClass `platform-gvisor` | Same |
| `imagePullPolicy: IfNotPresent` | Only `Always` allowed |
| `docker.io/library/busybox` | Registry not in the edge allow-list |

`tenant-standard` StorageClass is allowed. Hostname collision is the check that stops two tenants from publishing the same host to one Ingress controller. Cluster scope means the second claim loses even if it is in another namespace of the same tenant (`edge-apps` vs `edge-other`).

Service type rules do not isolate packets. A ClusterIP Service still needs [NetworkPolicy](network-policies.md). Empty `externalIPs` blocks a Service from claiming a node or load-balancer address the tenant does not own.

StorageClass, IngressClass, PriorityClass, and RuntimeClass are cluster-scoped. Owners cannot list them on the API server. Through the proxy, [GlobalProxySettings](capsule-proxy.md) can show the `env=tenant` subset. Admission still rejects a pod or PVC that names a platform class even if the owner guessed the name.

If a class field sets `default:`, Capsule can mutate an empty reference to that default. The lab's edge tenant defaults StorageClass to `tenant-standard` and PriorityClass to `tenant-default`.

## Rules evaluation, briefly

A rule can `allow`, `deny`, or `audit`. Later matching rules can override earlier ones for the same value. `namespaceSelector` limits a rule to some namespaces of the Tenant. Audiences can limit a rule to some users. This lab keeps rules small: one namespace metadata allow-list, one prod QoS allow-list.

Admission checks create and update. Installing a rule does not rewrite objects that already exist. Changing `environment` on a namespace changes which rules apply to later pods.

## What to inspect

```bash
kubectl get tenant solar -o jsonpath='{.spec.rules}' | jq
kubectl get tenant edge -o yaml
kubectl --as alice --as-group projectcapsule.dev -n solar-prod apply -f ...
```

A denial message names the webhook and the field. Deprecation warnings on apply of the Tenant are expected on 0.15.2.

## Limits

Capsule admission does not verify image signatures, seccomp profiles, or SBOM policy. Pair it with PSA and, if needed, Kyverno or Gatekeeper. [Admission best practices](https://projectcapsule.dev/docs/operating/best-practices/admission-policies/).

Related local docs: [tenants and permissions](tenants-and-permissions.md), [resource quotas](resource-quotas.md), [node placement](node-placement.md).
