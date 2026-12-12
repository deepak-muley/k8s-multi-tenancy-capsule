#!/usr/bin/env bash
# Install Capsule 0.15.2 and the Capsule Proxy into the KinD cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "${ROOT}/scripts/lib.sh"
ensure_kubectl "${ROOT}"
VERSION="${CAPSULE_VERSION:-0.15.2}"

kubectl config use-context kind-capsule >/dev/null

helm upgrade --install capsule \
  oci://ghcr.io/projectcapsule/charts/capsule \
  --version "${VERSION}" \
  --namespace capsule-system \
  --create-namespace \
  --values "${ROOT}/demo/values.yaml" \
  --timeout 10m

# Do not pass Helm --wait. The proxy certgen Job sets ttlSecondsAfterFinished,
# and Helm can sit in pending-install if that Job disappears before it is observed.
kubectl -n capsule-system rollout status deployment/capsule-controller-manager --timeout=180s
kubectl -n capsule-system rollout status daemonset/capsule-proxy --timeout=180s
kubectl -n capsule-system get pods
kubectl get crds | grep capsule.clastix.io
