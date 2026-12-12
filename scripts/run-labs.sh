#!/usr/bin/env bash
# Walk Capsule features on the local KinD cluster. Leaves the demo in place.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "${ROOT}/scripts/lib.sh"
ensure_kubectl "${ROOT}"
cd "${ROOT}"

FAILS=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILS=$((FAILS + 1)); }

expect_deny() {
  local desc="$1"
  shift
  local out
  if out="$("$@" 2>&1)"; then
    fail "${desc} (request was allowed)"
    printf '%s\n' "${out}" | sed 's/^/      /'
  else
    pass "${desc}"
    printf '%s\n' "${out}" | tail -n 1 | sed 's/^/      /'
  fi
}

expect_allow() {
  local desc="$1"
  shift
  local out
  if out="$("$@" 2>&1)"; then
    pass "${desc}"
  elif printf '%s\n' "${out}" | grep -qi 'already exists'; then
    pass "${desc} (already exists)"
  else
    fail "${desc}"
    printf '%s\n' "${out}" | sed 's/^/      /'
  fi
}

can_i() {
  # auth can-i exits 1 when the answer is "no". Do not let pipefail treat that as a crash.
  kubectl "$@" 2>/dev/null || true
}

alice() { kubectl --as=alice --as-group=projectcapsule.dev "$@"; }
bob() { kubectl --as=bob --as-group=projectcapsule.dev "$@"; }
carol() { kubectl --as=carol --as-group=projectcapsule.dev "$@"; }
nina() { kubectl --as=nina --as-group=projectcapsule.dev "$@"; }
erin() { kubectl --as=erin --as-group=projectcapsule.dev --as-group=solar-devops "$@"; }

kubectl config use-context kind-capsule >/dev/null

echo "== Lab 0: platform classes, tenants, owners =="
kubectl apply -f demo/manifests/01-platform.yaml
kubectl apply -f demo/manifests/02-tenants.yaml
kubectl wait --for=condition=Ready tenant/solar --timeout=60s
kubectl wait --for=condition=Ready tenant/wind --timeout=60s
pass "tenants solar and wind are Ready"
kubectl get tenant solar -o jsonpath='{.status.owners[*].name}{"\n"}'

echo "== Lab 1: namespace self-service =="
# Owners may patch namespaces, but they cannot get them. kubectl label/apply
# start with a GET, so the checks below use create and patch.
kubectl delete namespace solar-extra solar-fourth --ignore-not-found --wait=true >/dev/null
expect_deny "prefix is required" alice create namespace development --dry-run=server
expect_allow "solar-dev is created by alice" alice create namespace solar-dev
expect_deny "environment=staging is not an allowed label" \
  alice patch namespace solar-dev --type=merge -p '{"metadata":{"labels":{"environment":"staging"}}}'
expect_allow "environment=test is allowed" \
  alice patch namespace solar-dev --type=merge -p '{"metadata":{"labels":{"environment":"test"}}}'
expect_allow "solar-prod is created with environment=prod" alice create -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: solar-prod
  labels:
    environment: prod
EOF
expect_allow "solar-system is the third namespace" alice create namespace solar-system
# Admission counts namespaces from its cache. Wait until the three namespaces
# are visible, then prove the next create is denied. A previous run may have
# slipped a fourth namespace through that race; remove it first.
kubectl delete namespace solar-extra --ignore-not-found --wait=true >/dev/null
for _ in $(seq 1 30); do
  count="$(kubectl get tenant solar -o jsonpath='{.status.size}')"
  [[ "${count}" == "3" ]] && break
  sleep 1
done
expect_deny "namespace quota is 3" alice create namespace solar-extra
expect_deny "bob cannot create a solar namespace" bob create namespace solar-stolen
expect_allow "bob creates wind-a" bob create namespace wind-a

echo "      solar-dev labels:"
kubectl get ns solar-dev --show-labels | sed 's/^/      /'

echo "== Lab 2: RBAC inside the tenant =="
if [[ "$(can_i --as=alice --as-group=projectcapsule.dev auth can-i create deployments.apps -n solar-dev)" == yes ]]; then
  pass "alice is admin in solar-dev"
else
  fail "alice is admin in solar-dev"
fi
expect_deny "alice cannot edit the Tenant object" alice patch tenant solar --type=merge -p '{"metadata":{"labels":{"demo":"no"}}}'
if [[ "$(can_i --as=dave --as-group=projectcapsule.dev auth can-i get pods -n solar-dev)" == yes ]]; then
  pass "dave has view via additionalRoleBindings"
else
  fail "dave has view via additionalRoleBindings"
fi
if [[ "$(can_i --as=dave --as-group=projectcapsule.dev auth can-i create pods -n solar-dev)" == no ]]; then
  pass "dave cannot create pods"
else
  fail "dave cannot create pods"
fi
if [[ "$(can_i --as=erin --as-group=projectcapsule.dev --as-group=solar-devops auth can-i create namespaces)" == yes ]]; then
  pass "group solar-devops is a tenant owner"
else
  fail "group solar-devops is a tenant owner"
fi

echo "== Lab 3: workload rules (QoS and registries) =="
# ResourceQuota counts terminating pods. Clear leftovers so this lab hits the
# workload rules rather than the shared pod budget from a previous run.
# Also drop the prod LimitRange: its defaults turn an empty pod into Guaranteed
# and hide the QoS rule. Lab 7 puts the LimitRange back.
kubectl delete globaltenantresource prod-limitrange --ignore-not-found --wait=true >/dev/null 2>&1 || true
# Denied pod creates reserve quota for about two minutes. Remove the shared
# quota for this lab and create it again in lab 4, after these checks.
kubectl delete globalresourcequota solar-objects --ignore-not-found --wait=true >/dev/null 2>&1 || true
# Narrow the pool before the QoS pods. solar-prod must not carry a zero quota.
kubectl apply -f demo/manifests/04-resource-pool.yaml >/dev/null
for ns in solar-dev solar-prod solar-system; do
  kubectl -n "${ns}" delete pods --all --wait=true --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "${ns}" delete limitrange --all --ignore-not-found --wait=true >/dev/null 2>&1 || true
done
expect_deny "prod rejects BestEffort pods" alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: best-effort
  namespace: solar-prod
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
EOF
expect_allow "prod accepts a Guaranteed pod" alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: guaranteed
  namespace: solar-prod
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      resources:
        requests:
          cpu: 50m
          memory: 32Mi
        limits:
          cpu: 50m
          memory: 32Mi
EOF
expect_deny "quay.io is not an allowed registry" alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: quay
  namespace: solar-dev
spec:
  containers:
    - name: pause
      image: quay.io/prometheus/busybox:latest
EOF
alice -n solar-prod delete pod guaranteed --wait=false >/dev/null 2>&1 || true

echo "== Lab 4: shared GlobalResourceQuota =="
kubectl apply -f demo/manifests/03-quotas.yaml
alice -n solar-prod delete pod guaranteed --wait=true >/dev/null 2>&1 || true
alice -n solar-prod delete pod quota-1 quota-2 quota-3 --wait=true >/dev/null 2>&1 || true
alice -n solar-dev delete pod quota-1 quota-2 quota-3 --wait=true >/dev/null 2>&1 || true
kubectl get globalresourcequota solar-objects
# solar-prod is outside the ResourcePool, so these pods need no CPU request.
# Three more run in solar-dev, which has claimed capacity. One budget covers both.
for i in 1 2 3; do
  alice apply -f - <<EOF || true
apiVersion: v1
kind: Pod
metadata:
  name: quota-${i}
  namespace: solar-prod
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      resources:
        requests:
          cpu: 50m
          memory: 32Mi
        limits:
          cpu: 50m
          memory: 32Mi
EOF
done
for i in 1 2 3; do
  alice apply -f - <<EOF || true
apiVersion: v1
kind: Pod
metadata:
  name: quota-${i}
  namespace: solar-dev
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      resources:
        requests:
          cpu: 20m
          memory: 16Mi
EOF
done
expect_deny "the 7th pod exceeds the shared budget of 6" alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: quota-overflow
  namespace: solar-prod
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      resources:
        requests:
          cpu: 50m
          memory: 32Mi
        limits:
          cpu: 50m
          memory: 32Mi
EOF
# Drop the denial reservation so later labs can create pods immediately.
kubectl delete globalresourcequota solar-objects --wait=true >/dev/null
kubectl apply -f demo/manifests/03-quotas.yaml >/dev/null
alice -n solar-prod delete pod quota-1 quota-2 quota-3 --wait=true >/dev/null 2>&1 || true
alice -n solar-dev delete pod quota-1 quota-2 quota-3 --wait=true >/dev/null 2>&1 || true

echo "== Lab 5: ResourcePool and ResourcePoolClaim =="
alice patch namespace solar-dev --type=merge -p '{"metadata":{"labels":{"demo.example/pool":"claim"}}}' >/dev/null
alice patch namespace solar-system --type=merge -p '{"metadata":{"labels":{"demo.example/pool":"claim"}}}' >/dev/null
kubectl apply -f demo/manifests/04-resource-pool.yaml
expect_allow "solar-dev claims 200m from the pool" alice apply -f - <<'EOF'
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
EOF
expect_allow "solar-system claims 200m from the pool" alice apply -f - <<'EOF'
apiVersion: capsule.clastix.io/v1beta2
kind: ResourcePoolClaim
metadata:
  name: system-compute
  namespace: solar-system
spec:
  pool: solar-compute
  claim:
    requests.cpu: 200m
    requests.memory: 128Mi
EOF
# The claim controller is asynchronous.
for _ in $(seq 1 20); do
  if kubectl -n solar-dev get resourcequota 2>/dev/null | grep -q requests.cpu; then
    break
  fi
  sleep 1
done
kubectl -n solar-dev get resourcequota
expect_deny "a claim larger than the pool is rejected or stays unusable" alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: too-big
  namespace: solar-dev
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      resources:
        requests:
          cpu: "1"
          memory: 1Gi
EOF
expect_allow "a pod inside the claim is accepted" alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: sized
  namespace: solar-dev
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      resources:
        requests:
          cpu: 100m
          memory: 64Mi
        limits:
          cpu: 100m
          memory: 64Mi
EOF
alice -n solar-dev delete pod sized --wait=true >/dev/null 2>&1 || true

echo "== Lab 6: GlobalCustomQuota =="
kubectl apply -f demo/manifests/05-custom-quota.yaml
kubectl wait --for=condition=Ready globalcustomquota/solar-team-configmaps --timeout=60s
for ns in solar-dev solar-prod solar-system; do
  kubectl -n "${ns}" delete configmap counted-1 counted-2 counted-3 --ignore-not-found --wait=true >/dev/null 2>&1 || true
done
for _ in $(seq 1 20); do
  used="$(kubectl get globalcustomquota solar-team-configmaps -o jsonpath='{.status.usage.used}')"
  [[ "${used}" == "0" || -z "${used}" ]] && break
  sleep 1
done
expect_allow "first counted ConfigMap" alice apply -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: counted-1
  namespace: solar-dev
  labels:
    demo.example/counted: "true"
data:
  k: v
EOF
expect_allow "second counted ConfigMap in another namespace" alice apply -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: counted-2
  namespace: solar-prod
  labels:
    demo.example/counted: "true"
data:
  k: v
EOF
expect_deny "third counted ConfigMap exceeds the custom quota" alice apply -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: counted-3
  namespace: solar-system
  labels:
    demo.example/counted: "true"
data:
  k: v
EOF
expect_allow "an unlabelled ConfigMap is not counted" alice apply -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: not-counted
  namespace: solar-dev
data:
  k: v
EOF

echo "== Lab 7: replications =="
kubectl apply -f demo/manifests/06-replications.yaml
alice -n solar-system create serviceaccount replicator >/dev/null 2>&1 || true
for ns in solar-dev solar-prod solar-system; do
  alice -n "${ns}" create rolebinding replicator \
    --clusterrole=edit \
    --serviceaccount=solar-system:replicator >/dev/null 2>&1 || true
done
kubectl apply -f demo/manifests/10-tenant-resource.yaml
for _ in $(seq 1 30); do
  if kubectl -n solar-prod get limitrange 2>/dev/null | grep -q solar-prod-limits \
    && kubectl -n solar-dev get configmap tenant-banner >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
if kubectl -n solar-prod get limitrange | grep -q solar-prod-limits; then
  pass "LimitRange replicated into solar-prod"
else
  fail "LimitRange replicated into solar-prod"
fi
if kubectl -n solar-dev get limitrange 2>/dev/null | grep -q solar-prod-limits; then
  fail "LimitRange should not be in solar-dev"
else
  pass "LimitRange is not copied into non-prod namespaces"
fi
if kubectl -n solar-dev get configmap tenant-banner -o jsonpath='{.data.tenant}' | grep -qx solar; then
  pass "TenantResource rendered {{tenant.name}}"
else
  fail "TenantResource rendered {{tenant.name}}"
  kubectl -n solar-dev get configmap tenant-banner -o yaml | sed 's/^/      /' || true
fi
expect_deny "replicated ConfigMap is protected" alice -n solar-dev delete configmap tenant-banner

echo "== Lab 8: network isolation =="
kubectl apply -f demo/manifests/07-network.yaml
for _ in $(seq 1 30); do
  if kubectl -n solar-dev get networkpolicy capsule-default-deny >/dev/null 2>&1 \
    && kubectl -n wind-a get networkpolicy capsule-allow-same-tenant >/dev/null 2>&1; then
    break
  fi
  sleep 2
done
kubectl -n solar-dev get networkpolicy
kubectl -n wind-a get networkpolicy

alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: web
  namespace: solar-dev
  labels:
    app: web
spec:
  containers:
    - name: agnhost
      image: registry.k8s.io/e2e-test-images/agnhost:2.53
      args: ["serve-hostname", "--http=true", "--port=8080"]
      resources:
        requests:
          cpu: 50m
          memory: 32Mi
EOF
alice apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: solar-system
spec:
  containers:
    - name: agnhost
      image: registry.k8s.io/e2e-test-images/agnhost:2.53
      args: ["pause"]
      resources:
        requests:
          cpu: 50m
          memory: 32Mi
EOF
bob apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: client
  namespace: wind-a
spec:
  containers:
    - name: agnhost
      image: registry.k8s.io/e2e-test-images/agnhost:2.53
      args: ["pause"]
EOF
kubectl -n solar-dev wait --for=condition=Ready pod/web --timeout=180s
kubectl -n solar-system wait --for=condition=Ready pod/client --timeout=180s
kubectl -n wind-a wait --for=condition=Ready pod/client --timeout=180s
WEB_IP="$(kubectl -n solar-dev get pod web -o jsonpath='{.status.podIP}')"
# agnhost connect exits 0 when the TCP handshake succeeds.
if kubectl -n solar-system exec client -- /agnhost connect --protocol=tcp --timeout=5s "${WEB_IP}:8080"; then
  pass "same-tenant traffic is allowed"
else
  fail "same-tenant traffic is allowed"
fi
if kubectl -n wind-a exec client -- /agnhost connect --protocol=tcp --timeout=5s "${WEB_IP}:8080"; then
  fail "cross-tenant traffic should be denied"
else
  pass "cross-tenant traffic is denied"
fi

echo "== Lab 9: ingress, services, storage, priority, runtime =="
kubectl apply -f demo/manifests/08-edge-tenant.yaml
kubectl wait --for=condition=Ready tenant/edge --timeout=60s
expect_deny "edge tenant cannot be deleted" kubectl delete tenant edge --wait=false
expect_allow "carol creates edge-apps" carol create namespace edge-apps
expect_allow "carol creates edge-other" carol create namespace edge-other
expect_deny "hostname outside the tenant suffix" carol apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: bad-host
  namespace: edge-apps
spec:
  ingressClassName: tenant-nginx
  rules:
    - host: app.wind.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: web
                port:
                  number: 80
EOF
expect_allow "hostname under edge.example.com" carol apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: web
  namespace: edge-apps
spec:
  ingressClassName: tenant-nginx
  rules:
    - host: app.edge.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: web
                port:
                  number: 80
EOF
expect_deny "duplicate hostname is rejected at Cluster scope" carol apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: web
  namespace: edge-other
spec:
  ingressClassName: tenant-nginx
  rules:
    - host: app.edge.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: web
                port:
                  number: 80
EOF
expect_deny "wildcard hostnames are disabled" carol apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: wild
  namespace: edge-other
spec:
  ingressClassName: tenant-nginx
  rules:
    - host: "*.edge.example.com"
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: web
                port:
                  number: 80
EOF
expect_deny "platform IngressClass is not allowed" carol apply -f - <<'EOF'
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: platform
  namespace: edge-other
spec:
  ingressClassName: platform-nginx
  rules:
    - host: other.edge.example.com
      http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service:
                name: web
                port:
                  number: 80
EOF
expect_deny "NodePort services are disabled" carol apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: np
  namespace: edge-apps
spec:
  type: NodePort
  selector:
    app: web
  ports:
    - port: 80
EOF
expect_deny "LoadBalancer services are disabled" carol apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: lb
  namespace: edge-apps
spec:
  type: LoadBalancer
  selector:
    app: web
  ports:
    - port: 80
EOF
expect_deny "ExternalName services are disabled" carol apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: ext
  namespace: edge-apps
spec:
  type: ExternalName
  externalName: example.com
EOF
expect_deny "externalIPs are empty" carol apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: hijack
  namespace: edge-apps
spec:
  selector:
    app: web
  ports:
    - port: 80
  externalIPs:
    - 192.0.2.10
EOF
expect_deny "platform StorageClass is not allowed" carol apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: platform-disk
  namespace: edge-apps
spec:
  storageClassName: platform-only
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
EOF
expect_allow "tenant StorageClass is allowed" carol apply -f - <<'EOF'
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: tenant-disk
  namespace: edge-apps
spec:
  storageClassName: tenant-standard
  accessModes: ["ReadWriteOnce"]
  resources:
    requests:
      storage: 1Gi
EOF
expect_deny "platform PriorityClass is not allowed" carol apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: critical
  namespace: edge-apps
spec:
  priorityClassName: platform-critical
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      imagePullPolicy: Always
EOF
expect_deny "platform RuntimeClass is not allowed" carol apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: gvisor
  namespace: edge-apps
spec:
  runtimeClassName: platform-gvisor
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      imagePullPolicy: Always
EOF
expect_deny "IfNotPresent is not an allowed pull policy" carol apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: cached
  namespace: edge-apps
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
      imagePullPolicy: IfNotPresent
EOF
expect_deny "docker.io is not an allowed registry for edge" carol apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: dockerhub
  namespace: edge-apps
spec:
  containers:
    - name: pause
      image: docker.io/library/busybox:1.36
      imagePullPolicy: Always
EOF

echo "== Lab 10: node placement =="
if ! docker exec capsule-control-plane grep -q PodNodeSelector /etc/kubernetes/manifests/kube-apiserver.yaml; then
  docker exec capsule-control-plane sed -i \
    's/enable-admission-plugins=NodeRestriction/enable-admission-plugins=NodeRestriction,PodNodeSelector/' \
    /etc/kubernetes/manifests/kube-apiserver.yaml
  echo "      restarted kube-apiserver to enable PodNodeSelector"
  for _ in $(seq 1 60); do
    if kubectl get --raw=/readyz >/dev/null 2>&1 && kubectl get tenant solar >/dev/null 2>&1; then
      break
    fi
    sleep 2
  done
fi
kubectl label node capsule-worker pool=tenant --overwrite >/dev/null
for _ in $(seq 1 20); do
  if kubectl apply -f demo/manifests/09-node-tenant.yaml; then
    break
  fi
  sleep 3
done
kubectl get tenant placed >/dev/null
kubectl wait --for=condition=Ready tenant/placed --timeout=60s
expect_allow "nina creates placed-apps" nina create namespace placed-apps
ANN="$(kubectl get ns placed-apps -o jsonpath='{.metadata.annotations.scheduler\.alpha\.kubernetes\.io/node-selector}')"
if [[ "${ANN}" == *"pool=tenant"* ]]; then
  pass "namespace carries the tenant node selector annotation (${ANN})"
else
  fail "namespace node selector annotation (got '${ANN}')"
fi
expect_allow "placed pod is admitted" nina apply -f - <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: pinned
  namespace: placed-apps
spec:
  containers:
    - name: pause
      image: registry.k8s.io/pause:3.10
EOF
kubectl -n placed-apps wait --for=condition=Ready pod/pinned --timeout=60s || true
SEL="$(kubectl -n placed-apps get pod pinned -o jsonpath='{.spec.nodeSelector.pool}')"
NODE="$(kubectl -n placed-apps get pod pinned -o jsonpath='{.spec.nodeName}')"
if [[ "${SEL}" == "tenant" && "${NODE}" == "capsule-worker" ]]; then
  pass "pod pinned to pool=tenant on ${NODE}"
else
  fail "pod node selector (selector=${SEL} node=${NODE})"
fi

echo "== Lab 11: cordon and ServiceAccount promotion =="
kubectl patch tenant solar --type=merge -p '{"spec":{"cordoned":true}}'
expect_deny "cordoned tenant rejects writes" alice -n solar-dev create configmap frozen --from-literal=a=b
kubectl patch tenant solar --type=merge -p '{"spec":{"cordoned":false}}'
expect_allow "uncordoned tenant accepts writes" \
  alice -n solar-dev create configmap thawed --from-literal=a=b --dry-run=server

alice -n solar-system create serviceaccount gitops --dry-run=client -o yaml | alice apply -f -
expect_allow "alice promotes the gitops ServiceAccount" \
  alice -n solar-system label serviceaccount gitops owner.projectcapsule.dev/promote=true --overwrite
for _ in $(seq 1 20); do
  if kubectl get tenant solar -o jsonpath='{.status.owners[*].name}' | grep -q 'system:serviceaccount:solar-system:gitops'; then
    break
  fi
  sleep 1
done
if [[ "$(can_i --as=system:serviceaccount:solar-system:gitops --as-group=projectcapsule.dev auth can-i create namespaces)" == yes ]]; then
  pass "promoted ServiceAccount can create namespaces"
else
  fail "promoted ServiceAccount can create namespaces"
  kubectl get tenant solar -o jsonpath='{.status.owners}' | jq . | sed 's/^/      /'
fi

echo "== Lab 12: Capsule Proxy =="
mkdir -p demo/output
(
  cd demo/output
  "${ROOT}/scripts/create-user.sh" alice solar projectcapsule.dev
)
CA="$(kubectl -n capsule-system get secret capsule-proxy -o jsonpath='{.data.ca}')"
# create-user.sh points at the API server with its CA. Listing namespaces
# there is cluster-scoped RBAC and is denied.
if KUBECONFIG="${ROOT}/demo/output/alice-solar.kubeconfig" kubectl get ns >/dev/null 2>&1; then
  fail "alice listing namespaces on the API server should be forbidden"
else
  pass "API server hides cluster-scoped namespace lists from alice"
fi
# The proxy certificate is not the API server CA. kubectl config set stores
# the already-base64 secret value without encoding it again.
KUBECONFIG="${ROOT}/demo/output/alice-solar.kubeconfig" \
  kubectl config set clusters.kind-capsule.certificate-authority-data "${CA}" >/dev/null
KUBECONFIG="${ROOT}/demo/output/alice-solar.kubeconfig" \
  kubectl config set clusters.kind-capsule.server https://127.0.0.1:9001 >/dev/null
PROXY_NS="$(KUBECONFIG="${ROOT}/demo/output/alice-solar.kubeconfig" kubectl get ns -o name | sort)"
printf '%s\n' "${PROXY_NS}" | sed 's/^/      /'
if printf '%s\n' "${PROXY_NS}" | grep -q 'namespace/solar-dev' \
  && printf '%s\n' "${PROXY_NS}" | grep -q 'namespace/wind-a'; then
  fail "proxy should not show wind namespaces to alice"
elif printf '%s\n' "${PROXY_NS}" | grep -q 'namespace/solar-dev' \
  && ! printf '%s\n' "${PROXY_NS}" | grep -q 'namespace/kube-system'; then
  pass "proxy lists only alice's namespaces"
else
  fail "proxy namespace list was unexpected"
fi
kubectl apply -f demo/manifests/11-proxy.yaml
sleep 2
PROXY_SC="$(KUBECONFIG="${ROOT}/demo/output/alice-solar.kubeconfig" kubectl get storageclass -o name 2>&1 || true)"
printf '%s\n' "${PROXY_SC}" | sed 's/^/      /'
if printf '%s\n' "${PROXY_SC}" | grep -q 'tenant-standard' \
  && ! printf '%s\n' "${PROXY_SC}" | grep -q 'platform-only'; then
  pass "GlobalProxySettings returns only labelled StorageClasses"
else
  fail "GlobalProxySettings StorageClass filter"
fi

echo
if [[ "${FAILS}" -eq 0 ]]; then
  echo "All labs passed."
else
  echo "${FAILS} lab check(s) failed."
  exit 1
fi
