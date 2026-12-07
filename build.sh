#!/bin/sh
# Build the flashable zip: pmos-compat-flashable-v<version>.zip
set -e
cd "$(dirname "$0")"
ROOT=$(pwd)

VERSION=$(grep -o 'PMOS_COMPAT_VERSION="[0-9.]*"' pmos-compat.sh | cut -d'"' -f2)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT

mkdir -p "$STAGE/META-INF/com/google/android" "$STAGE/tools"
cp zip/update-binary "$STAGE/META-INF/com/google/android/update-binary"
cp zip/updater-script "$STAGE/META-INF/com/google/android/updater-script"
cp pmos-compat.sh "$STAGE/tools/pmos-compat.sh"
chmod 755 "$STAGE/META-INF/com/google/android/update-binary" "$STAGE/tools/pmos-compat.sh"

rm -f "pmos-compat-flashable-v${VERSION}.zip"
(cd "$STAGE" && zip -qrX "$ROOT/pmos-compat-flashable-v${VERSION}.zip" META-INF tools)
echo "built: pmos-compat-flashable-v${VERSION}.zip"
unzip -l "pmos-compat-flashable-v${VERSION}.zip"
