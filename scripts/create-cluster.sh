#!/usr/bin/env bash
# Create the local KinD cluster used by the Capsule walkthrough.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "${ROOT}/scripts/lib.sh"
ensure_kubectl "${ROOT}"
KIND_IMAGE="${KIND_IMAGE:-kindest/node:v1.32.2}"

if kind get clusters 2>/dev/null | grep -qx capsule; then
  echo "KinD cluster 'capsule' already exists."
  kubectl config use-context kind-capsule >/dev/null
  exit 0
fi

echo "Creating KinD cluster capsule with ${KIND_IMAGE}"
kind create cluster \
  --name capsule \
  --image "${KIND_IMAGE}" \
  --config "${ROOT}/demo/kind.yaml" \
  --wait 180s

kubectl config use-context kind-capsule >/dev/null
kubectl get nodes
