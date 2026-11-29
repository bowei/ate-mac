#!/usr/bin/env bash
# Assembles build/Substrate.app from the Swift app, the Homebrew limactl,
# the released kubectl-ate, and the outputs of build-image.sh (all but the disk
# image, which the app downloads).
# The app is ad-hoc signed, which is enough to run it on this Mac.
set -o errexit -o nounset -o pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${ROOT}/build"
APP="${BUILD}/Substrate.app"

# The disk image is downloaded by the app on first start, from the release
# scripts/publish-image.sh makes. BUNDLE_IMAGE=1 puts it in the app instead,
# which makes the DMG about 2 GB larger.
BUNDLE_IMAGE="${BUNDLE_IMAGE:-0}"
required=(kubeconfig image.env)
if [[ "${BUNDLE_IMAGE}" == "1" ]]; then required+=(substrate.qcow2); fi
for f in "${required[@]}"; do
  if [[ ! -f "${BUILD}/${f}" ]]; then
    echo "error: ${BUILD}/${f} not found; run scripts/build-image.sh first" >&2
    exit 1
  fi
done
# shellcheck source=/dev/null
source "${BUILD}/image.env"

LIMACTL="$(realpath "$(command -v limactl)")"
LIMA_PREFIX="$(cd "$(dirname "${LIMACTL}")/.." && pwd)"

echo "==> Building the Swift app"
swift build -c release --package-path "${ROOT}/app"

echo "==> Assembling ${APP}"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources/lima/bin" \
  "${APP}/Contents/Resources/lima/share/lima" "${APP}/Contents/Resources/bin"
RES="${APP}/Contents/Resources"

cp "$(swift build -c release --package-path "${ROOT}/app" --show-bin-path)/AteMac" "${APP}/Contents/MacOS/Substrate"
sed "s/@VERSION@/${SUBSTRATE_REV}/g" "${ROOT}/app/Resources/Info.plist" > "${APP}/Contents/Info.plist"

# limactl finds the guest agent in ../share/lima relative to itself.
cp "${LIMACTL}" "${RES}/lima/bin/limactl"
chmod u+w "${RES}/lima/bin/limactl"
cp "${LIMA_PREFIX}/share/lima/lima-guestagent.Linux-aarch64.gz" "${RES}/lima/share/lima/"

# The release's own kubectl-ate, checked against its published checksum. It is
# cached in build/, keyed by version.
KUBECTL_ATE="kubectl-ate-darwin-arm64"
DOWNLOAD="${BUILD}/download/${SUBSTRATE_REV}"
if [[ ! -f "${DOWNLOAD}/${KUBECTL_ATE}" ]]; then
  mkdir -p "${DOWNLOAD}"
  base="https://github.com/agent-substrate/substrate/releases/download/${SUBSTRATE_REV}"
  curl -fsSL -o "${DOWNLOAD}/${KUBECTL_ATE}.sha256" "${base}/${KUBECTL_ATE}.sha256"
  curl -fsSL -o "${DOWNLOAD}/${KUBECTL_ATE}" "${base}/${KUBECTL_ATE}"
fi
(cd "${DOWNLOAD}" && shasum -a 256 -c "${KUBECTL_ATE}.sha256") || {
  rm -rf "${DOWNLOAD}"
  echo "error: ${KUBECTL_ATE} does not match its checksum" >&2
  exit 1
}
install -m 0755 "${DOWNLOAD}/${KUBECTL_ATE}" "${RES}/bin/kubectl-ate"

cp "${ROOT}/lima/runtime.yaml.tmpl" "${ROOT}/app/Resources/ate-mac-stats.py" \
  "${BUILD}/kubeconfig" "${BUILD}/image.env" "${RES}/"
if [[ "${BUNDLE_IMAGE}" == "1" ]]; then
  # A clone, so the multi-GB image takes no extra space.
  cp -c "${BUILD}/substrate.qcow2" "${RES}/"
fi

ICONSET="${BUILD}/AppIcon.iconset"
rm -rf "${ICONSET}"
mkdir -p "${ICONSET}"
swift "${ROOT}/scripts/make-icon.swift" "${ROOT}/ate-logo-with-border.png" "${BUILD}/icon.png"
for s in 16 32 128 256 512; do
  sips -z "${s}" "${s}" "${BUILD}/icon.png" --out "${ICONSET}/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "${BUILD}/icon.png" --out "${ICONSET}/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "${ICONSET}" -o "${RES}/AppIcon.icns"

echo "==> Signing"
codesign --force --sign - --entitlements "${ROOT}/app/Resources/limactl.entitlements" "${RES}/lima/bin/limactl"
codesign --force --sign - "${RES}/bin/kubectl-ate"
codesign --force --sign - "${APP}"

echo "==> Done: ${APP}"
