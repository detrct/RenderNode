#!/usr/bin/env bash
# Installs Docker and the NVIDIA container toolkit inside the "render-host" WSL system.
# Run once as root. It replaces /etc/wsl.conf, so use a WSL system made only for RenderNode.
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Run this as root." >&2; exit 1; }
. /etc/os-release
[ "$ID" = "ubuntu" ] || { echo "This script supports Ubuntu only." >&2; exit 1; }

# "metadata" is required: without it, agents' folders are not separated from each other.
# Interop is off so nothing in WSL can start Windows programs.
cat > /etc/wsl.conf <<'CONF'
[boot]
systemd=true

[automount]
enabled=true
options="metadata,uid=1000,gid=1000,umask=002"

[interop]
enabled=false
appendWindowsPath=false
CONF

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl gnupg
install -m 0755 -d /etc/apt/keyrings

curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable" \
    > /etc/apt/sources.list.d/docker.list

curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
    | gpg --batch --yes --dearmor -o /etc/apt/keyrings/nvidia-container-toolkit.gpg
echo "deb [signed-by=/etc/apt/keyrings/nvidia-container-toolkit.gpg] https://nvidia.github.io/libnvidia-container/stable/deb/$(dpkg --print-architecture) /" \
    > /etc/apt/sources.list.d/nvidia-container-toolkit.list

apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin nvidia-container-toolkit
nvidia-ctk runtime configure --runtime=docker

echo "Done. Now run in PowerShell: wsl --terminate render-host"
