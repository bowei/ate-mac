#!/usr/bin/env bash
# Executed inside the guest by run.sh; stdin is the context tar.
set -euo pipefail
url="${1:?Buildx URL required}"
sha="${2:?Buildx checksum required}"
tag="${3:?image tag required}"
cache=/var/cache/ate-mac/example
export DOCKER_CONFIG="${cache}/docker"
unset DOCKER_CONTEXT BUILDX_BUILDER DOCKER_TLS_VERIFY DOCKER_CERT_PATH
mkdir -p "${cache}/contexts" "${DOCKER_CONFIG}/cli-plugins"

# Keep Docker's engine build cache and the verified plugin across example runs.
# Only this invocation's context/download is removed, including on failure.
context=""
for ((attempt=0; attempt<10; attempt++)); do
  candidate="${cache}/contexts/hello-$$-${RANDOM}"
  if mkdir -m 700 "${candidate}"; then
    context="${candidate}"
    break
  fi
done
[[ -n "${context}" ]] || { echo "error: cannot allocate guest context" >&2; exit 1; }
trap 'rm -rf -- "${context}"' EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

plugin="${DOCKER_CONFIG}/cli-plugins/docker-buildx"
if ! printf '%s  %s\n' "${sha}" "${plugin}" | sha256sum --check --status >/dev/null 2>&1; then
  echo "==> Downloading the pinned Buildx plugin"
  curl -fLsS --connect-timeout 30 --speed-limit 1024 --speed-time 60 --retry 3 \
    -o "${context}/docker-buildx" "${url}"
  printf '%s  %s\n' "${sha}" "${context}/docker-buildx" | sha256sum --check --status
  chmod 0755 "${context}/docker-buildx"
  mv "${context}/docker-buildx" "${plugin}"
fi
tar -xf - -C "${context}"
docker buildx build --builder default --load -t "${tag}" "${context}"
docker push "${tag}"
