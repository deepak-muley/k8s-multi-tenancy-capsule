#!/usr/bin/env bash
# Shared setup for the local Capsule labs.
ensure_kubectl() {
  local root="$1"
  if [[ -x "${root}/.tools/kubectl" ]]; then
    export PATH="${root}/.tools:${PATH}"
    return
  fi
  local os arch
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  arch="$(uname -m)"
  case "${arch}" in
    x86_64) arch="amd64" ;;
    arm64|aarch64) arch="arm64" ;;
  esac
  mkdir -p "${root}/.tools"
  echo "Downloading kubectl v1.32.2 for ${os}/${arch}"
  curl -fsSL -o "${root}/.tools/kubectl" \
    "https://dl.k8s.io/release/v1.32.2/bin/${os}/${arch}/kubectl"
  chmod +x "${root}/.tools/kubectl"
  export PATH="${root}/.tools:${PATH}"
}
