#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
read -r URL SHA < <(python3 - "${ROOT}/build/dependencies.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))["bootstrap"]
print(d["url"], d["sha256"])
PY
)
REPO="$(git -C "${ROOT}" remote get-url origin | sed -E 's#^(git@github.com:|https://github.com/)##; s#\.git$##')"
shasum -a 256 "${ROOT}/build/bootstrap.tar.gz" | grep -q "^${SHA} " || {
  echo "error: bootstrap checksum doesn't match dependencies.json" >&2; exit 1;
}
if [[ "${PUBLISH_BOOTSTRAP_DRY_RUN:-0}" == "1" ]]; then
  echo "Verified bootstrap-${SHA:0:16}: ${URL}"
  exit 0
fi
if ASSETS="$(gh release view "bootstrap-${SHA:0:16}" --repo "${REPO}" --json assets 2>/dev/null)"; then
  DIGEST="$(printf '%s' "${ASSETS}" | python3 -c 'import json,sys; print(next((a.get("digest") or "" for a in json.load(sys.stdin)["assets"] if a["name"]=="bootstrap.tar.gz"), ""))')"
  if [[ "${DIGEST}" == "sha256:${SHA}" ]]; then
    echo "Verified existing bootstrap release: ${URL}"
    exit 0
  fi
  echo "error: existing release has missing or mismatched assets; inspect it before publishing" >&2
  exit 1
fi
gh release create "bootstrap-${SHA:0:16}" "${ROOT}/build/bootstrap.tar.gz" \
  --repo "${REPO}" --title "First-run installer ${SHA:0:16}" \
  --latest=false \
  --notes "Pinned Substrate installer and assets. SHA-256: ${SHA}. No VM or container images."
echo "Published ${URL}"
