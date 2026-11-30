#!/usr/bin/env bash
# Builds the hello actor from hello/Dockerfile and runs it on the Substrate
# app's cluster:
#
#   1. builds the image inside the VM and pushes it to the VM's registry
#   2. creates the ate-hello namespace and its WorkerPool
#   3. creates the ate-hello atespace and the hello ActorTemplate
#   4. waits for the template's golden snapshot, then creates actor hello-1
#
# Safe to rerun after editing hello/: it replaces the template and the actor.
set -o errexit -o nounset -o pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=env.sh
source "${DIR}/env.sh"

NS="ate-hello"
TEMPLATE="hello"
ACTOR="hello-1"

example_preflight
if [[ -z "${SUBSTRATE_VERSION}" ]]; then
  echo "error: app substrate-version missing; finish Substrate setup" >&2
  exit 1
fi
# shellcheck source=build-dependencies.sh
source "${DIR}/build-dependencies.sh"

echo "==> Building the image"
# The registry container publishes its port 5000 on the VM's localhost.
port="$(guest docker port kind-registry 5000/tcp | head -n1)"
port="${port##*:}"
if [[ ! "${port}" =~ ^[0-9]+$ ]]; then
  echo "error: the guest registry has no published port" >&2
  exit 1
fi
tag="localhost:${port}/hello:latest"
COPYFILE_DISABLE=1 tar -C "${DIR}/hello" -cf - . |
  guest bash -c "$(cat "${DIR}/build-hello.sh")" build-hello \
    "${BUILDX_URL}" "${BUILDX_SHA256}" "${tag}"
# Templates need a digest-pinned reference, such as
# localhost:5101/hello@sha256:...
image="$(guest docker inspect --format '{{index .RepoDigests 0}}' "${tag}")"
if [[ ! "${image}" =~ ^localhost:${port}/hello@sha256:[0-9a-f]{64}$ ]]; then
  echo "error: the pushed hello image has no valid registry digest" >&2
  exit 1
fi
echo "image: ${image}"

echo "==> Creating the worker pool"
# The release's gVisor worker image, which the cluster does not otherwise run.
# The pool needs a digest reference; this one is resolved in the VM.
worker_image="${IMAGE_REPO}/ateworker-gvisor:${SUBSTRATE_VERSION}"
guest docker pull "${worker_image}"
worker_image="$(guest docker inspect --format '{{index .RepoDigests 0}}' "${worker_image}")"
if [[ ! "${worker_image}" =~ ^[a-zA-Z0-9./:_-]+@sha256:[0-9a-f]{64}$ ]]; then
  echo "error: the released worker image has no valid registry digest" >&2
  exit 1
fi
echo "worker image: ${worker_image}"
sed "s|@WORKER_IMAGE@|${worker_image}|" "${DIR}/workerpool.yaml" | kubectl apply -f -
if ! kubectl -n "${NS}" rollout status "deployment/${TEMPLATE}" --timeout=5m; then
  echo "error: the worker didn't start. If its pod is Pending, the VM is out of memory:" >&2
  echo "raise Memory in Settings and Restart" >&2
  exit 1
fi

echo "==> Creating the actor template"
if ! ate get atespace "${NS}" >/dev/null 2>&1; then
  ate create atespace "${NS}"
fi
# Templates are immutable, so a rerun deletes the old actor and template.
if ate get actor "${ACTOR}" -a "${NS}" >/dev/null 2>&1; then
  ate delete actor "${ACTOR}" -a "${NS}"
fi
if ate get actor-template "${TEMPLATE}" -a "${NS}" >/dev/null 2>&1; then
  ate delete actor-template "${TEMPLATE}" -a "${NS}"
fi
sed "s|@IMAGE@|${image}|" "${DIR}/actor-template.yaml" | ate create actor-template -f -

echo "==> Waiting for the golden snapshot"
# Substrate boots the template once and snapshots it; actors start from that.
deadline=$((SECONDS + 300))
until ate get actor-template "${TEMPLATE}" -a "${NS}" -o json 2>/dev/null | grep -q goldenTag; do
  if ((SECONDS > deadline)); then
    echo "error: no golden snapshot after 5 minutes; source example/env.sh, then kubectl -n ${NS} logs deployment/${TEMPLATE}" >&2
    exit 1
  fi
  sleep 3
done

echo "==> Creating actor ${ACTOR}"
ate create actor "${ACTOR}" -a "${NS}" --template "${TEMPLATE}"

printf -v shell_setup 'ATE_MAC_STATE=%q; source %q' "${ATE_MAC_STATE}" "${DIR}/env.sh"
printf -v cleanup_command 'ATE_MAC_STATE=%q %q' "${ATE_MAC_STATE}" "${DIR}/cleanup.sh"
cat <<EOF

Done. To talk to it:

  ${shell_setup}
  kubectl-ate proxy actor ${ACTOR} -a ${NS}     # serves localhost:8000
  curl localhost:8000                           # in another terminal

To clean up: ${cleanup_command}
EOF
