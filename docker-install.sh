#!/usr/bin/env bash
# Install Docker CE on Ubuntu/Debian. Idempotent: exits early if docker exists.
set -Eeuo pipefail

if command -v docker >/dev/null 2>&1; then
  echo "==> Docker already installed: $(docker --version)"
  exit 0
fi

command -v apt-get >/dev/null 2>&1 || { echo "ERROR: apt-get required (Ubuntu/Debian only)"; exit 1; }

echo "==> Installing Docker CE"
sudo apt-get update
sudo apt-get install -y ca-certificates curl gnupg
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc
sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo systemctl enable --now docker
sudo usermod -aG docker "${SUDO_USER:-$USER}" || true
echo "==> Docker installed. You may need to log out/in for group membership to apply."
