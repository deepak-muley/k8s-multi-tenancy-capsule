# Teleport and Headlamp impersonation with Capsule

The [Capsule overview](https://projectcapsule.dev/docs/overview/) draws tenant users talking to Capsule Proxy, and a second box of **impersonating apps**: Headlamp, Teleport, and the OpenShift console. Those apps sit in front of Kubernetes. They authenticate a person, then send API requests **as that person**. Capsule Proxy is the piece that makes those impersonated requests show a tenant-scoped cluster.

This lab installs Capsule 0.15.2 and Capsule Proxy. It does **not** install Teleport or Headlamp. The request path below is the one the overview diagram and the official integration pages describe, mapped onto the same proxy this lab already runs on `127.0.0.1:9001`.

| Piece | Role |
| --- | --- |
| Person | Signs in to Teleport or Headlamp. Never talks to the API server with a cluster-admin kubeconfig. |
| Impersonating app | Authenticates the person, then calls Kubernetes as that user (and their groups). |
| Capsule Proxy | Resolves the caller, filters cluster-scoped lists, then impersonates that user toward the API server. |
| Kubernetes API | Authenticates Capsule Proxy, authorizes the impersonated user, and runs Capsule admission. |
| Capsule controller | Writes RoleBindings and labels namespaces. It does not sit on the UI request path. |

Official pages: [Proxy](https://projectcapsule.dev/docs/proxy/), [Teleport](https://projectcapsule.dev/ecosystem/integrations/teleport/), [Headlamp](https://projectcapsule.dev/ecosystem/integrations/headlamp/), [Authentication](https://projectcapsule.dev/docs/operating/setup/authentication/).

## Why the UI has to hit the proxy

Kubernetes RBAC can say "alice may `get` pods in `solar-dev`". It cannot say "list only the namespaces alice owns". `list namespaces` is cluster-scoped. This lab reproduces that against the real API server:

```text
namespaces is forbidden: User "alice" cannot list resource "namespaces"
at the cluster scope
```

A dashboard that lists namespaces, or Teleport that runs `kubectl get ns` for a tenant user, hits the same wall if it talks to the API server. Granting every tenant user cluster-wide `list` on Namespaces would show every tenant's names. Capsule Proxy keeps the Kubernetes API and filters the list.

The proxy is a filter on **its** path. A kubeconfig, Teleport agent, or Headlamp install that still points at `https://kubernetes.default.svc` skips the filter. Direct API calls stay `Forbidden` for owners, which is the safe default. Anyone who can reach the API server directly also skips the proxy. See [walkthrough lab 12](walkthrough.md#12-capsule-proxy) and [building multi-tenancy](building-multi-tenancy.md).

## What "impersonation" means on this path

There are two hops. Mixing them up is how a UI either shows the whole cluster or shows nothing.

### Hop 1: the app talks as the person

**Teleport.** The person logs in with `tsh`. `tsh kube login` writes a kubeconfig that points at the Teleport proxy. `kubectl` then talks to Teleport, not to Kubernetes. Inside the cluster, `teleport-kube-agent` (the Teleport Kubernetes Service) authenticates with **its own ServiceAccount** and sends:

```text
Authorization: Bearer <teleport-kube-agent token>
Impersonate-User: alice
Impersonate-Group: projectcapsule.dev
```

The Teleport role decides those values. The Capsule Teleport demo maps `kubernetes_users: [alice]` and `kubernetes_groups: [tenant-wind]`. This lab's Capsule install honors group `projectcapsule.dev`, so a production Teleport role for alice would include that group (or whatever group is listed in `CapsuleConfiguration.spec.users`). Capsule ignores identities it does not recognize. [Configuration](https://projectcapsule.dev/docs/operating/setup/configuration/).

Kubernetes impersonation requires the agent ServiceAccount to hold `impersonate` on users and groups. Teleport's Kubernetes access docs describe that model: the agent is a proxy identity, and RBAC then applies to the impersonated user. [Teleport Kubernetes access](https://goteleport.com/docs/enroll-resources/kubernetes-access/getting-started/).

**Headlamp.** The Capsule Headlamp page uses in-cluster Headlamp plus OIDC. The person signs in at the identity provider. Headlamp then calls Kubernetes with that person's token. The API server (and Capsule Proxy) must accept the token's audience. Headlamp uses a **confidential** OIDC client. The Kubernetes API, by default, validates a public client. The official page therefore uses a Kubernetes `AuthenticationConfiguration` with two audiences and `audienceMatchPolicy: MatchAny`, for example `kubernetes` and `headlamp`. Username and groups come from token claims (`email`, `groups` in the published example).

Headlamp can also forward `Impersonate-User` headers if a reverse proxy in front of it injects them. The Capsule integration page does not rely on that. It points Headlamp at Capsule Proxy and lets OIDC supply the user.

In both products the Kubernetes identity that Capsule sees must be the **person** (alice, group `projectcapsule.dev`), not the Teleport agent ServiceAccount and not Headlamp's own ServiceAccount. If Capsule only ever sees the app's ServiceAccount, every tenant user looks like the same identity and tenant filtering cannot work.

### Hop 2: Capsule Proxy talks as the person

Capsule Proxy listens on port **9001**. For each request it:

1. Authenticates the caller. Supported types are bearer token, TLS client certificate, and `X-Forwarded-Client-Cert`. This lab's proxy values prefer `BearerToken,TLSCertificate`.
2. If the request carries `Impersonate-User` / `Impersonate-Group`, resolves that impersonated identity. Capsule Proxy 0.15.2 does this by creating a `SubjectAccessReview` that asks whether the **authenticated caller** (the Teleport agent ServiceAccount) may `impersonate` that user and those groups. The feature gate `SkipImpersonationReview` skips that review. Leave it **off**. The proxy docs call it dangerous: any caller could then claim any user.
3. For a filtered route such as `GET /api/v1/namespaces`, lists namespaces with its own credentials, keeps the ones this user owns or can see through RoleBinding reflection, and returns that subset.
4. For ordinary namespaced calls, forwards to the API server using the proxy ServiceAccount plus `Impersonate-User` and `Impersonate-Group` rebuilt from the resolved identity. Incoming impersonation headers are sanitized first, so a client cannot smuggle extra groups.

The API server then authenticates Capsule Proxy, authorizes **alice**, and runs Capsule webhooks. Two ServiceAccounts need impersonation rights:

- Capsule Proxy's ServiceAccount, so the proxy can act as alice toward the API server. The Helm chart grants that.
- The Teleport agent ServiceAccount, so the proxy's `SubjectAccessReview` succeeds. Pointing the agent at Capsule Proxy changes the destination of the request. It does not remove the Kubernetes impersonation check.

Headlamp with OIDC usually skips hop-1 impersonation headers. The bearer token **is** alice, TokenReview returns alice, and the proxy impersonates alice toward the API server.

```text
alice
  |
  |  Teleport login, or Headlamp OIDC
  v
Teleport kube agent          Headlamp
  |  SA token +                 |  alice's OIDC token
  |  Impersonate-User: alice    |  (groups from the token)
  +-------------+---------------+
                |
                v
        Capsule Proxy :9001
          resolve identity
          filter LIST namespaces / cluster-scoped reads
          Impersonate-User: alice
                |
                v
        Kubernetes API server
          RBAC as alice
          Capsule admission
```

Ignored proxy identities (`ignoredUsernames`, `ignoredUserGroups`) skip filtering and keep native RBAC. Use that for platform admins, not for tenant users.

## Point the app at Capsule Proxy

Both official integrations do the same three things:

1. Set `KUBERNETES_SERVICE_HOST` to `capsule-proxy.capsule-system.svc` and `KUBERNETES_SERVICE_PORT` to `9001`. In-cluster clients otherwise use the API server Service.
2. Trust the CA in the Secret named `capsule-proxy`. That Secret is the one the proxy itself uses, not a separate self-signed CA Secret. The Teleport and Headlamp pages both say this.
3. Install the app in `capsule-system` so it can mount that Secret. If the app lives in another namespace, copy or replicate the CA (the Capsule pages mention cert-manager trust bundles).

Teleport `teleport-kube-agent` values from the Capsule page:

```yaml
extraEnv:
  - name: KUBERNETES_SERVICE_HOST
    value: capsule-proxy.capsule-system.svc
  - name: KUBERNETES_SERVICE_PORT
    value: "9001"
extraVolumes:
  - name: kube-api-access-capsule
    projected:
      sources:
        - serviceAccountToken:
            path: token
        - secret:
            items:
              - key: ca
                path: ca.crt
            name: capsule-proxy
        - downwardAPI:
            items:
              - fieldRef:
                  apiVersion: v1
                  fieldPath: metadata.namespace
                path: namespace
extraVolumeMounts:
  - mountPath: /var/run/secrets/kubernetes.io/serviceaccount
    name: kube-api-access-capsule
    readOnly: true
```

Headlamp needs the same host and port, plus the proxy CA in the process trust store. The published Helm values copy Alpine's CA bundle, append `capsule-proxy`'s `ca.crt`, and mount the result at `/etc/ssl/`. They also set `OIDC_ISSUER_URL`, `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET`, and `OIDC_USE_ACCESS_TOKEN=false` so Headlamp sends the ID token the API server can validate. Full values: [Headlamp integration](https://projectcapsule.dev/ecosystem/integrations/headlamp/).

This lab already publishes the proxy on the KinD worker at `127.0.0.1:9001` and stores the CA in Secret `capsule-proxy` in `capsule-system`. A local Headlamp or Teleport agent on this cluster would use that Service and that Secret. The lab's human path is alice's client certificate against `https://127.0.0.1:9001`, which is hop 2 without hop 1.

## What each product must get right

### Teleport

| Setting | Why |
| --- | --- |
| Teleport role `kubernetes_users` / `kubernetes_groups` | Becomes `Impersonate-User` and `Impersonate-Group`. The group must be a Capsule user group. |
| Agent `KUBERNETES_SERVICE_*` | Sends impersonated requests to Capsule Proxy. |
| Agent ServiceAccount `impersonate` on users and groups | Capsule Proxy asks the API server whether that ServiceAccount may impersonate alice. Teleport's chart normally binds this. |
| Agent trust of `capsule-proxy` CA | The proxy serves TLS on 9001. This lab generates that certificate in the chart. |
| Capsule Tenant owners | `alice` must own a Tenant, or have a RoleBinding the proxy can reflect. Otherwise the filtered namespace list is empty. |
| Direct API still locked down | `tsh kube login` only helps if the agent cannot be bypassed by a kubeconfig aimed at port 6443. |

The Capsule Teleport demo then expects:

- `kubectl get namespace` succeeds, because the agent talks to Capsule Proxy.
- Creating a namespace with the wrong prefix fails, because Capsule admission still runs.
- Creating a namespace with the tenant prefix succeeds for the owner.

`ProxyClusterScoped` plus [ProxySettings](https://projectcapsule.dev/docs/proxy/proxysettings/) can then let the same user list labeled StorageClasses through the proxy, which is what this lab already shows for alice.

### Headlamp

| Setting | Why |
| --- | --- |
| OIDC confidential client | Headlamp holds a client secret. The API server must accept tokens issued for that client. |
| `AuthenticationConfiguration` audiences | Public `kubernetes` client for kubectl, confidential `headlamp` client for the UI, `MatchAny`. |
| Claim mapping | Capsule and RBAC see the username and groups from the token. Those groups must include the Capsule user group. |
| Headlamp `KUBERNETES_SERVICE_*` | Namespace lists go through Capsule Proxy. |
| Proxy CA in Headlamp's trust store | Headlamp is a Go program. The official values set the CA bundle Headlamp uses to verify Capsule Proxy. |
| Capsule Headlamp plugin | Optional UI for Tenant objects and usage. It does not replace the proxy. [Headlamp plugin](https://projectcapsule.dev/ecosystem/integrations/headlamp/). |

Headlamp talking to the API server with alice's token still gets `Forbidden` on `list namespaces`. Headlamp talking to Capsule Proxy with the same token gets alice's namespaces.

## How this lab's identities map

| Lab identity | How the lab presents it | How Teleport or Headlamp would present it |
| --- | --- | --- |
| `alice`, owner of `solar` | `kubectl --as alice --as-group projectcapsule.dev`, and a client cert whose CN is alice and O is `projectcapsule.dev` | Teleport impersonates user `alice` and group `projectcapsule.dev`. Headlamp sends alice's OIDC token with that group. |
| `dave`, view in solar namespaces | User `dave`, group `projectcapsule.dev`, RoleBinding `view` | Same user and group. Namespace listing for non-owners needs the proxy RoleBinding reflector, which this install turns on (`roleBindingReflector: true`). [Reflection](https://projectcapsule.dev/docs/proxy/reflection/). |
| Platform admin | The KinD admin kubeconfig | Put that user or group in the proxy `ignoredUsernames` / `ignoredUserGroups` so the UI still sees the whole cluster. |

`--as` is a lab shortcut. A real cluster uses OIDC, client certificates, or an impersonating gateway. Capsule does not implement login. It consumes the Kubernetes user and groups the API server (or the proxy) already resolved.

## Failure modes

- **App still uses the API server.** Namespace list is `Forbidden`, or a cluster-admin token shows every namespace. Check `KUBERNETES_SERVICE_HOST`.
- **App cannot verify Capsule Proxy TLS.** Mount the `capsule-proxy` Secret CA, not the cluster CA, unless you issued the proxy certificate from the cluster CA.
- **Teleport role omits the Capsule group.** The API call may succeed as user alice while Capsule ignores the request because alice is not in a Capsule user group. Namespace create then fails the prefix webhook, or Capsule never treats alice as an owner.
- **Headlamp token audience rejected.** The API server and Capsule Proxy both validate bearer tokens. Add the Headlamp client ID to the authenticator audiences.
- **Proxy sees the app ServiceAccount, not the person.** Tenant filtering follows the resolved user. Impersonation headers or the user's OIDC token must survive to Capsule Proxy.
- **Teleport agent cannot impersonate.** Capsule Proxy returns unauthorized: `the current user ... cannot impersonate the user alice`. Bind `impersonate` on users and groups to the agent ServiceAccount.
- **`SkipImpersonationReview=true`.** Any client that can reach the proxy can claim to be any user. Keep the default.
- **UI kubeconfig aimed at the API server as a break-glass path.** The proxy filter never runs.

## What this repository does not run

Teleport and Headlamp are documented here from the Capsule overview diagram and the official integration pages. Reproducing them needs a Teleport cluster or an OIDC provider, which this KinD lab does not start. The proxy behavior those apps depend on is already installed: `demo/values.yaml` enables the proxy, RoleBinding reflection, and `ProxyClusterScoped`. Lab 12 in [the walkthrough](walkthrough.md#12-capsule-proxy) is the same filtered `list namespaces` a Teleport or Headlamp user would see.

Related local docs: [Capsule Proxy](capsule-proxy.md), [network policies](network-policies.md), [resource quotas](resource-quotas.md).
