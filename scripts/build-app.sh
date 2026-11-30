#!/usr/bin/env bash
# The app ships only UI, pinned dependency metadata, and setup scripts.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${ROOT}/build"
APP="${BUILD}/Substrate.app"
"${ROOT}/scripts/build-bootstrap.sh"
VERSION="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["substrateVersion"])' "${BUILD}/dependencies.json")"

swift build -c release --package-path "${ROOT}/app"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources/guest"
RES="${APP}/Contents/Resources"
cp "$(swift build -c release --package-path "${ROOT}/app" --show-bin-path)/AteMac" "${APP}/Contents/MacOS/Substrate"
sed "s/@VERSION@/${VERSION}/g" "${ROOT}/app/Resources/Info.plist" > "${APP}/Contents/Info.plist"
cp "${BUILD}/dependencies.json" "${ROOT}/lima/runtime.yaml.tmpl" \
  "${ROOT}/app/Resources/ate-mac-stats.py" "${ROOT}/app/Resources/limactl.entitlements" "${RES}/"
cp "${ROOT}/guest/ate-ctr" "${ROOT}/guest/"*.{sh,py,service,conf} "${RES}/guest/"

ICONSET="${BUILD}/AppIcon.iconset"
rm -rf "${ICONSET}"
mkdir -p "${ICONSET}"
swift "${ROOT}/scripts/make-icon.swift" "${ROOT}/ate-logo-with-border.png" "${BUILD}/icon.png"
for s in 16 32 128 256 512; do
  sips -z "${s}" "${s}" "${BUILD}/icon.png" --out "${ICONSET}/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "${BUILD}/icon.png" --out "${ICONSET}/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "${ICONSET}" -o "${RES}/AppIcon.icns"
codesign --force --sign - "${APP}"
echo "==> Done: ${APP}"
