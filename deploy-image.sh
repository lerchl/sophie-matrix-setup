#!/bin/bash
set -euo pipefail

SERVICE_NAME=$1
VERSION=${2:-latest}
GITHUB_REPO="lerchl/$SERVICE_NAME"

if [ "$VERSION" = "latest" ]; then
  RELEASE=$(curl -sf "https://api.github.com/repos/${GITHUB_REPO}/releases/latest")
else
  RELEASE=$(curl -sf "https://api.github.com/repos/${GITHUB_REPO}/releases/tags/$VERSION")
fi

RELEASE_VERSION=$(echo "$RELEASE" | jq -r '.tag_name')
RELEASE_VERSION_STRIPPED="${RELEASE_VERSION#v}"

podman pull "ghcr.io/lerchl/$SERVICE_NAME:$RELEASE_VERSION_STRIPPED"

# Swap and restart
systemctl is-active --quiet "$SERVICE_NAME" && systemctl stop "$SERVICE_NAME" || true
podman tag "ghcr.io/lerchl/$SERVICE_NAME:$RELEASE_VERSION_STRIPPED" "ghcr.io/lerchl/$SERVICE_NAME:deployed"
systemctl start "$SERVICE_NAME"

echo "Deployed $SERVICE_NAME $RELEASE_VERSION"
