#!/usr/bin/env bash
# Publishes the parts of the disk image build-image.sh made as a GitHub
# release named image-<IMAGE_ID>, which is where the app's image.env points.
# Needs gh, logged in with write access to this repository. Run it before
# distributing an app built from the same image.env.
set -o errexit -o nounset -o pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${ROOT}/build"
if [[ ! -f "${BUILD}/image.env" || ! -d "${BUILD}/image-parts" ]]; then
  echo "error: no image in ${BUILD}; run scripts/build-image.sh first" >&2
  exit 1
fi
# shellcheck source=/dev/null
source "${BUILD}/image.env"

tag="image-${IMAGE_ID}"
gh release create "${tag}" "${BUILD}"/image-parts/substrate.qcow2.* \
  --repo "$(git -C "${ROOT}" remote get-url origin | sed -E 's#^(git@github.com:|https://github.com/)##; s#\.git$##')" \
  --title "Disk image ${IMAGE_ID}" \
  --notes "Disk image for Substrate ${SUBSTRATE_REV}, in ${IMAGE_PARTS} parts that the app downloads and joins on first start. SHA-256 of the joined image: ${IMAGE_SHA256}."
echo "==> Published ${IMAGE_URL}"
