#!/usr/bin/env bash
# Until Substrate releases ate-setup, publish its installer and source assets,
# not a prebuilt VM. The app downloads this bundle during first-run setup.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${ROOT}/build"
mkdir -p "${BUILD}"
read -r VERSION COMMIT < <(python3 - "${ROOT}/app/Resources/dependencies.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print(d["substrateVersion"], d["substrateCommit"])
PY
)
SRC="${BUILD}/bootstrap-source-${COMMIT}"
if [[ ! -d "${SRC}/.git" ]]; then
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "${VERSION}" \
    https://github.com/agent-substrate/substrate.git "${SRC}"
fi
[[ "$(git -C "${SRC}" rev-parse HEAD)" == "${COMMIT}" ]] || {
  echo "error: bootstrap source doesn't match the pinned commit" >&2; exit 1;
}
STAGE="${BUILD}/bootstrap-stage-${COMMIT}"
ARCHIVE="${BUILD}/bootstrap-${COMMIT}.tar.gz"
mkdir -p "${STAGE}/bin"
if [[ ! -f "${ARCHIVE}" ]]; then
  git -C "${SRC}" archive HEAD | tar -xf - -C "${STAGE}"
  (cd "${SRC}" && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
    go build -trimpath -ldflags="-s -w" -o "${STAGE}/bin/ate-setup" ./cmd/ate-setup)
  COPYFILE_DISABLE=1 tar -czf "${ARCHIVE}" -C "${STAGE}" .
fi
cp "${ARCHIVE}" "${BUILD}/bootstrap.tar.gz"
ORIGIN="$(git -C "${ROOT}" remote get-url origin | sed -E 's#^(git@github.com:|https://github.com/)##; s#\.git$##')"
python3 - "${ROOT}/app/Resources/dependencies.json" "${BUILD}" "${ORIGIN}" <<'PY'
import hashlib, json, pathlib, sys
base, build, repo = sys.argv[1], pathlib.Path(sys.argv[2]), sys.argv[3]
d = json.load(open(base))
sha = hashlib.sha256((build / "bootstrap.tar.gz").read_bytes()).hexdigest()
d["bootstrap"] = {
    "url": f"https://github.com/{repo}/releases/download/bootstrap-{sha[:16]}/bootstrap.tar.gz",
    "sha256": sha,
}
(build / "dependencies.json").write_text(json.dumps(d, indent=2) + "\n")
print(f"Bootstrap: {d['bootstrap']['url']}")
PY
