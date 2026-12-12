#!/usr/bin/env bash
# Vendored from https://github.com/projectcapsule/capsule/blob/v0.15.2/hack/create-user.sh
# Issues a Kubernetes client certificate for a Capsule user and writes a kubeconfig.
# Usage: ./scripts/create-user.sh <user> <tenant> [group]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "${ROOT}/scripts/lib.sh"
ensure_kubectl "${ROOT}"

USER_NAME="${1:?user}"
TENANT="${2:?tenant}"
GROUP="${3:-projectcapsule.dev}"

TMPDIR="$(mktemp -d)"
trap 'rm -rf "${TMPDIR}"' EXIT

MERGED_GROUPS="$(echo "/O=${GROUP}" | sed "s/,/\/O=/g")"
openssl genrsa -out "${USER_NAME}-${TENANT}.key" 2048
openssl req -new -key "${USER_NAME}-${TENANT}.key" -subj "/CN=${USER_NAME}${MERGED_GROUPS}" -out "${TMPDIR}/${USER_NAME}-${TENANT}.csr"

kubectl delete csr "${USER_NAME}-${TENANT}" --ignore-not-found >/dev/null

cat <<EOF | kubectl apply -f -
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: ${USER_NAME}-${TENANT}
spec:
  signerName: kubernetes.io/kube-apiserver-client
  groups:
    - system:authenticated
  request: $(base64 < "${TMPDIR}/${USER_NAME}-${TENANT}.csr" | tr -d '\n')
  usages:
    - digital signature
    - key encipherment
    - client auth
EOF

kubectl certificate approve "${USER_NAME}-${TENANT}" >/dev/null
for _ in $(seq 1 20); do
  if kubectl get csr "${USER_NAME}-${TENANT}" -o jsonpath='{.status.certificate}' | grep -q .; then
    break
  fi
  sleep 1
done
kubectl get csr "${USER_NAME}-${TENANT}" -o jsonpath='{.status.certificate}' | base64 --decode > "${USER_NAME}-${TENANT}.crt"

CONTEXT="$(kubectl config current-context)"
CLUSTER="$(kubectl config view -o jsonpath="{.contexts[?(@.name == \"${CONTEXT}\")].context.cluster}")"
SERVER="$(kubectl config view -o jsonpath="{.clusters[?(@.name == \"${CLUSTER}\")].cluster.server}")"
CA="$(kubectl config view --flatten -o jsonpath="{.clusters[?(@.name == \"${CLUSTER}\")].cluster.certificate-authority-data}")"

cat > "${USER_NAME}-${TENANT}.kubeconfig" <<EOF
apiVersion: v1
kind: Config
current-context: ${USER_NAME}-${TENANT}
preferences: {}
clusters:
  - name: ${CLUSTER}
    cluster:
      certificate-authority-data: ${CA}
      server: ${SERVER}
contexts:
  - name: ${USER_NAME}-${TENANT}
    context:
      cluster: ${CLUSTER}
      user: ${USER_NAME}
users:
  - name: ${USER_NAME}
    user:
      client-certificate: ${USER_NAME}-${TENANT}.crt
      client-key: ${USER_NAME}-${TENANT}.key
EOF

echo "wrote ${USER_NAME}-${TENANT}.kubeconfig"
