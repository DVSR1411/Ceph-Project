#!/usr/bin/env bash
# Install kind (Kubernetes-in-Docker). Idempotent: exits early if kind exists.
set -Eeuo pipefail

KIND_VERSION="${KIND_VERSION:-v0.33.0}"

if command -v kind >/dev/null 2>&1; then
  echo "==> kind already installed: $(kind --version)"
  exit 0
fi

arch="$(dpkg --print-architecture 2>/dev/null || uname -m)"
case "$arch" in
  amd64|x86_64) arch="amd64" ;;
  arm64|aarch64) arch="arm64" ;;
  *) echo "ERROR: unsupported arch for kind install: $arch"; exit 1 ;;
esac

echo "==> Installing kind ${KIND_VERSION} (${arch})"
curl -fsSL -o /tmp/kind "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${arch}"
chmod +x /tmp/kind
sudo mv /tmp/kind /usr/local/bin/kind
echo "==> kind installed: $(kind --version)"
