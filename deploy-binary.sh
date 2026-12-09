#!/bin/bash
set -euo pipefail
SERVICE_NAME=$1
VERSION=${2:-latest}
BINARY_PATH="/usr/local/bin/$SERVICE_NAME"
GITHUB_REPO="lerchl/$SERVICE_NAME"
API="https://api.github.com/repos/${GITHUB_REPO}"

if [ "$VERSION" = "latest" ]; then
  RELEASE=$(curl -sf "$API/releases/latest")

elif [[ "$VERSION" =~ ^v?[0-9]+(\.[0-9]+)?$ ]]; then
  # Wildcard: "1" -> newest 1.x.y, "1.4" -> newest 1.4.x
  WANT="${VERSION#v}"
  # Matches the prefix only if followed by a dot or the end, so "1" does not match "10.0.0"
  PATTERN="^${WANT//./\\.}(\\.|\$)"

  RELEASES=$(curl -sf "$API/releases?per_page=100")

  TAG=$(echo "$RELEASES" | jq -r --arg re "$PATTERN" '
      .[]
      | select(.draft == false and .prerelease == false)
      | (.tag_name | ltrimstr("v")) as $v
      | select($v | test($re))
      | [.tag_name, $v] | @tsv' \
    | sort -t$'\t' -k2,2V | tail -n1 | cut -f1)

  if [ -z "$TAG" ]; then
    echo "No release of $GITHUB_REPO matches version '$VERSION'" >&2
    exit 1
  fi
  RELEASE=$(curl -sf "$API/releases/tags/$TAG")

else
  # Exact tag
  RELEASE=$(curl -sf "$API/releases/tags/$VERSION")
fi

RELEASE_VERSION=$(echo "$RELEASE" | jq -r '.tag_name')

DOWNLOAD_URL=$(echo "$RELEASE" | jq -r --arg name "$SERVICE_NAME-linux-aarch64" \
  '.assets[] | select(.name == $name) | .browser_download_url')
if [ -z "$DOWNLOAD_URL" ]; then
  echo "Release $RELEASE_VERSION has no asset $SERVICE_NAME-linux-aarch64" >&2
  exit 1
fi

wget -O "$BINARY_PATH.new" "$DOWNLOAD_URL"
chmod +x "$BINARY_PATH.new"

# Swap and restart
systemctl is-active --quiet "$SERVICE_NAME" && systemctl stop "$SERVICE_NAME" || true
mv "$BINARY_PATH.new" "$BINARY_PATH"
systemctl start "$SERVICE_NAME"

echo "Deployed $SERVICE_NAME $RELEASE_VERSION"
