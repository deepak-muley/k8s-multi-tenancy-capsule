# How network policies work with Capsule

Capsule does not filter packets. It labels tenant namespaces, replicates NetworkPolicy objects into those namespaces, and can reject NetworkPolicy specs that grant forbidden CIDRs. The CNI decides whether a packet is dropped. KinD's kindnet enforces native NetworkPolicy, which is why this lab can prove isolation with a TCP connection.

This page is the mechanism. Lab 8 in [the walkthrough](walkthrough.md#8-network-isolation) is the run. The official baseline is [Networking best practices](https://projectcapsule.dev/docs/operating/best-practices/networking/). Packet rules themselves are [Kubernetes NetworkPolicy](https://kubernetes.io/docs/concepts/services-networking/network-policies/).

## Default on a shared cluster

Without NetworkPolicy, every pod can open a connection to every other pod, including pods in another tenant. Namespaces do not change that. A Capsule Tenant groups namespaces for RBAC and admission. It does not install a network boundary by itself.

Two tenants on this cluster, `solar` and `wind`, share nodes, the CNI, and the cluster DNS. Isolation is a policy the platform copies into every tenant namespace, plus a CNI that loads that policy.

## What Capsule contributes

| Layer | Object | What it does |
| --- | --- | --- |
| Membership | Namespace label `capsule.clastix.io/tenant=<name>` | Lets a policy say "same tenant" without listing namespace names. Capsule writes this label when it accepts a namespace. |
| Replication | `GlobalTenantResource` | Copies NetworkPolicy objects into every selected tenant namespace, including namespaces the owner creates later. Templates can use `{{tenant.name}}`. |
| Protection | `policy.protect: true` | Capsule admission rejects owner edits and deletes of the replicated objects. |
| Admission | Tenant `rules[].enforce.network.policies` | Can allow or deny **CIDR grants** inside a NetworkPolicy the tenant writes. It does not install connectivity. [Network enforcement](https://projectcapsule.dev/docs/rules/enforcement/network/). |
| Service exposure | Tenant rules for Service type, `externalIPs`, Ingress hosts | Stops a tenant from publishing a path around ClusterIP. Complementary to NetworkPolicy. Lab 9 uses the older `serviceOptions` / `ingressOptions` fields on tenant `edge`. |

Capsule never becomes the CNI. If the CNI ignores NetworkPolicy, the objects still appear in `kubectl get networkpolicy` and traffic still flows.

## The baseline this lab installs

`demo/manifests/07-network.yaml` is a cluster-scoped `GlobalTenantResource` named `tenant-network-baseline`. It selects tenants labeled `demo.example/isolate=true` (`solar` and `wind`) and creates three policies in every namespace of those tenants:

1. **`capsule-default-deny`**. Empty `podSelector`, `policyTypes: [Ingress, Egress]`. Once a pod is selected by a policy of that type, traffic in that direction is denied unless another policy allows it.
2. **`capsule-allow-same-tenant`**. Ingress from, and egress to, namespaces whose `capsule.clastix.io/tenant` label equals `{{tenant.name}}`. For solar that renders as `solar`. Pods in `solar-dev` can talk to pods in `solar-system`. Pods in `wind-a` cannot.
3. **`capsule-allow-dns`**. Egress to UDP/TCP 53 on pods labeled `k8s-app=kube-dns` in `kube-system`. Default-deny egress would otherwise break name lookup.

```yaml
ingress:
  - from:
      - namespaceSelector:
          matchLabels:
            capsule.clastix.io/tenant: "{{tenant.name}}"
```

The official example adds a fourth policy, `capsule-allow-platform-ingress`, so monitoring or an ingress controller in a namespace labeled `company.com/system=true` can reach tenant pods. This lab omits that policy. Nothing in the lab scrapes tenant pods from a platform namespace.

`resyncPeriod: 60s` makes the controller rewrite the replicas. `deletion: Remove` deletes the replicas if the `GlobalTenantResource` goes away. `creation: Owner` records Capsule as the owner of the generated objects.

When alice later creates `solar-dev`, Capsule accepts the namespace, labels it `capsule.clastix.io/tenant=solar`, and the replicator writes the three policies into `solar-dev`. The owner does not apply them.

## How a connection is decided

Kubernetes NetworkPolicy is additive and directional.

- A pod with **no** policy selecting it accepts all traffic.
- A pod selected by at least one Ingress policy accepts a packet only if **some** Ingress rule allows it. The same is true for Egress.
- A connection needs **both** sides: the client's egress policy and the server's ingress policy.
- Rules from several policies are unioned. A second allow policy widens access. There is no "deny" rule in native NetworkPolicy; deny is the absence of an allow after default-deny.

For the lab probe, `agnhost` in `solar-dev` listens on 8080. A client in `solar-system` connects to the pod IP:

- `solar-system` egress allows destinations in tenant `solar`.
- `solar-dev` ingress allows sources in tenant `solar`.
- The TCP handshake succeeds.

The same connect from `wind-a`:

- `wind-a` egress allows destinations in tenant `wind` only.
- `solar-dev` ingress allows sources in tenant `solar` only.
- The handshake times out.

The lab treats timeout as deny and a completed handshake as allow. A cluster whose CNI ignores NetworkPolicy would succeed in both directions. That is the test that matters. Replication `Ready` only means the objects were written.

DNS is a separate allow. After default-deny egress, a pod that cannot reach CoreDNS fails in ways that look like application bugs. Check that the DNS namespace and labels match the policy. This lab uses `kube-system` and `k8s-app=kube-dns`. NodeLocal DNSCache or host-networked DNS needs a different allowance.

## What the owner can still do

Tenant owners in this lab receive the namespace `admin` ClusterRole. That role can create NetworkPolicies. Native policies are additive, so alice can apply:

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-all
  namespace: solar-dev
spec:
  podSelector: {}
  policyTypes: [Ingress, Egress]
  ingress:
    - {}
  egress:
    - {}
```

`protect: true` stops her from deleting `capsule-default-deny`. It does not stop `allow-all`. After that object exists, `solar-dev` accepts traffic the baseline meant to drop, including from `wind`.

Production choices, from the Capsule networking page:

- Remove NetworkPolicy write from the tenant role, so only the replicated baseline exists.
- Enforce a cluster-scoped policy the tenant cannot edit: Kubernetes `ClusterNetworkPolicy` in the `Admin` tier, a Calico tier, or a Cilium clusterwide policy. Capsule can still create those with a `GlobalTenantResource` of `scope: Tenant`. The CNI must implement that API. kindnet in this lab enforces native NetworkPolicy only.

CIDR enforcement on Tenant rules is a third control. It inspects `ipBlock` grants when someone creates or updates a NetworkPolicy. It does not constrain `podSelector` or `namespaceSelector`. An allow-all with empty peers grants every address. Rules apply to later admissions; they do not rewrite policies that already exist.

## Service and Ingress rules are not packet filters

Lab 9 denies NodePort, LoadBalancer, ExternalName, and `externalIPs` on tenant `edge`, and restricts Ingress hosts to `*.edge.example.com`. Those webhooks stop a tenant from exposing a Service on a node port or claiming another tenant's hostname. A ClusterIP Service still needs NetworkPolicy to decide which pods may connect to the backends. Capsule's networking page says this directly: Service admission controls configuration. It does not isolate the tenant network.

Also outside NetworkPolicy:

- `hostNetwork` and `hostPort` pods. This lab stamps Pod Security `baseline` on tenant namespaces so those settings are rejected.
- Writes to `Endpoints` / `EndpointSlice`, which can redirect Service traffic.
- A process that already runs on the node network.

## How to read the objects on this cluster

```bash
kubectl get globaltenantresource tenant-network-baseline
kubectl -n solar-dev get networkpolicy
kubectl -n solar-dev get networkpolicy capsule-allow-same-tenant -o yaml
kubectl get ns solar-dev --show-labels
```

The rendered same-tenant policy in `solar-dev` must select `capsule.clastix.io/tenant: solar`. If the template failed to render, the selector would still contain `{{tenant.name}}` and same-tenant traffic would fail.

The connectivity check the lab uses:

```bash
WEB_IP="$(kubectl -n solar-dev get pod web -o jsonpath='{.status.podIP}')"
kubectl -n solar-system exec client -- /agnhost connect --protocol=tcp --timeout=5s "${WEB_IP}:8080"
kubectl -n wind-a exec client -- /agnhost connect --protocol=tcp --timeout=5s "${WEB_IP}:8080"
```

First command succeeds. Second times out.

## Limits that stay with the platform

Shared nodes share a kernel. NetworkPolicy does not stop a container breakout. Cross-tenant isolation here is CNI policy plus admission, on one API server and one etcd.

A policy that exists is not proof. Always open a connection from the same tenant and from another tenant after you change the CNI, the baseline, or owner RBAC.

Related local docs: [replication](replication.md), [resource quotas](resource-quotas.md), [building multi-tenancy](building-multi-tenancy.md).
