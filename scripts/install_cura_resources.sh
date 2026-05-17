#!/usr/bin/env bash
set -euo pipefail

DEST="${1:-workflows/cura-resources}"
TAG="${CURA_TAG:-4.13.1}"
TMP="$(mktemp -d)"

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

echo "Installing Cura resources into: $DEST"
echo "Using Cura tag/branch: $TAG"

if ! git ls-remote --tags https://github.com/Ultimaker/Cura.git | grep -q "refs/tags/${TAG}$"; then
  echo "Tag ${TAG} not found, falling back to master"
  TAG="master"
fi

git clone --depth 1 --branch "$TAG" --filter=blob:none --sparse https://github.com/Ultimaker/Cura.git "$TMP/cura"
cd "$TMP/cura"
git sparse-checkout set resources
mkdir -p "$OLDPWD/$DEST"
rsync -a --delete resources/ "$OLDPWD/$DEST/"

echo "Done. Example env:"
echo "  export CURA_ENGINE_SEARCH_PATH=$OLDPWD/$DEST"
