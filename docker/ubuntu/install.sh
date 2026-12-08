#!/usr/bin/env bash

echo "Updating & upgrading system"

sudo apt update

sudo apt upgrade -y

echo "System upgraded"

echo "Uninstalling old versions"

sudo apt remove $(dpkg --get-selections docker.io docker-compose docker-compose-v2 docker-doc docker-buildx podman-docker containerd runc | cut -f1)

echo "Setting up apt repository"

# Add Docker's official GPG key:
sudo apt update
sudo apt install ca-certificates curl
sudo install -m 0755 -d /etc/apt/keyrings
sudo curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
sudo chmod a+r /etc/apt/keyrings/docker.asc

# Add the repository to Apt sources:
sudo tee /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/ubuntu
Suites: $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF

sudo apt update

echo "Installing docker"

sudo apt install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin -y


if ! sudo systemctl is-active --quiet docker; then
    sudo systemctl start docker
fi

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}") )" &> /dev/null && pwd )

bash $SCRIPT_DIR/../unix/post-installation.sh