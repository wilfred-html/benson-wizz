#!/bin/zsh
# Makes the extension's toolbar and store icons from Benson's app icon (Resources/AppIcon.icns).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="${ROOT}/browser-extension/extension/icons"
SOURCE="${ROOT}/Resources/AppIcon.icns"
mkdir -p "${OUT}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/benson-icons.XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
iconutil -c iconset "${SOURCE}" -o "${WORK}/app.iconset"

# The app icon has its own drawing for the small sizes.
for size in 16 32 128; do
  cp "${WORK}/app.iconset/icon_${size}x${size}.png" "${OUT}/icon${size}.png"
done
sips -z 48 48 "${WORK}/app.iconset/icon_256x256.png" --out "${OUT}/icon48.png" > /dev/null
echo "Icons written to ${OUT}"
