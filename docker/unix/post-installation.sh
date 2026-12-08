#!/usr/bin/env bash

echo "Running docker post installation"

sudo groupadd docker

sudo usermod -aG docker $USER

newgrp docker

echo "You may want to logout and log back in to use docker without sudo"