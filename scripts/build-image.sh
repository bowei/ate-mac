#!/usr/bin/env bash
# Builds the guest disk image the app boots.
#
# Starts a Lima VM with rootful Docker, checks out the Substrate release in
# substrate.version, and runs its kind flow against that Docker:
# hack/create-kind-cluster.sh and ate-setup deploy, with the release images
# from ghcr.io/agent-substrate/substrate. Before exporting the disk it removes
# those images from the kind node. They are not part of the image: the node
# pulls them from the registry the first time the app starts the cluster.
#
# The Mac needs no container CLI: scripts/shim/docker goes on PATH and runs
# docker in the VM, which is where the daemon has always been.
#
# Outputs, in build/:
#   substrate.qcow2   the disk image
#   image-parts/      the disk image in parts a GitHub release can hold, for
#                     scripts/publish-image.sh. The app downloads them on its
#                     first start, so the DMG doesn't carry the image.
#   kubeconfig        admin kubeconfig for the cluster, context "ate-mac"
#   image.env         API_PORT, SUBSTRATE_REV (the release tag), IMAGE_ID, which
#                     the app uses to tell that the image changed, and where to
#                     download the image from: IMAGE_URL, IMAGE_PARTS,
#                     IMAGE_PART_SIZE, IMAGE_SIZE and IMAGE_SHA256
#   substrate/        the Substrate checkout, which build-app.sh does not need
set -o errexit -o nounset -o pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="${ROOT}/build"
# The Substrate release to install, and where its images are published.
SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-$(tr -d '[:space:]' < "${ROOT}/substrate.version")}"
IMAGE_REPO="${IMAGE_REPO:-ghcr.io/agent-substrate/substrate}"
SUBSTRATE_SRC="${BUILD}/substrate"
VM="ate-mac-build"
CONVERT_VM="ate-mac-convert"
# Not 5001, so the build doesn't collide with a dev registry on this Mac.
REGISTRY_PORT="${REGISTRY_PORT:-5101}"
# Set to 1 to keep kind's observability stack (otel collector, Prometheus,
# Jaeger). It costs about 600MB of memory.
WITH_OBSERVABILITY="${WITH_OBSERVABILITY:-0}"
# Where scripts/publish-image.sh puts the image parts, which the app downloads.
# Defaults to a release named image-<IMAGE_ID> of this repository's origin.
IMAGE_BASE_URL="${IMAGE_BASE_URL:-}"
# A GitHub release asset can't exceed 2 GiB.
IMAGE_PART_SIZE=$((1000 * 1024 * 1024))
# Set to 1 to keep the build VM around for debugging.
KEEP_VM="${KEEP_VM:-0}"
# Overrides the build VM's memory in lima/build.yaml, which is sized for a
# 16GiB Mac. Raise it on a Mac with more to spare.
BUILD_MEMORY="${BUILD_MEMORY:-}"

for tool in limactl kubectl go git python3; do
  if ! command -v "${tool}" >/dev/null; then
    echo "error: ${tool} not found" >&2
    exit 1
  fi
done

mkdir -p "${BUILD}"
export LIMA_HOME="${BUILD}/lima"

echo "==> Checking out Substrate ${SUBSTRATE_VERSION}"
# ate-setup installs the manifests from the checkout, which has to be the
# release whose images it installs.
if [[ "$(git -C "${SUBSTRATE_SRC}" describe --tags --exact-match 2>/dev/null || true)" != "${SUBSTRATE_VERSION}" ]]; then
  rm -rf "${SUBSTRATE_SRC}"
  git -c advice.detachedHead=false clone --quiet --depth 1 --branch "${SUBSTRATE_VERSION}" \
    https://github.com/agent-substrate/substrate.git "${SUBSTRATE_SRC}"
fi

echo "==> Creating build VM '${VM}'"
limactl delete --force "${VM}" >/dev/null 2>&1 || true
set_args=()
if [[ -n "${BUILD_MEMORY}" ]]; then
  set_args=(--set ".memory = \"${BUILD_MEMORY}\"")
fi
limactl start --name="${VM}" --tty=false ${set_args[@]+"${set_args[@]}"} "${ROOT}/lima/build.yaml"

# Everything below, and everything the Substrate flow shells out to, reaches
# the VM's daemon through scripts/shim/docker. DOCKER_HOST is deliberately not
# set: the shim's docker runs in the guest, where the forwarded host socket
# path does not exist. The VM still forwards it to
# "${LIMA_HOME}/${VM}/sock/docker.sock" for a Docker API client on the Mac.
export ATE_SHIM_VM="${VM}"
export PATH="${ROOT}/scripts/shim:${PATH}"
export KUBECONFIG="${BUILD}/kubeconfig"
rm -f "${KUBECONFIG}"

echo "==> Creating kind cluster"
cd "${SUBSTRATE_SRC}"
KIND_REGISTRY_PORT="${REGISTRY_PORT}" hack/create-kind-cluster.sh

echo "==> Installing Substrate"
export ATE_INSTALL_KIND=true
export NO_DEV_ENV=true
# Nothing is built: the node pulls the release images from IMAGE_REPO. This
# image only ever boots on Apple Silicon, where the node pulls linux/arm64.
# --ingress-allowed-spiffe-ids is gone from ate-setup; the router takes its
# allowed IDs from manifests/ate-install/atenet-router.yaml, and only
# --ingress-auth-mode=static-mtls requires any. The default mode,
# deprecated-insecure, is what this install has always ended up with.
go run ./cmd/ate-setup deploy ate-system --credential-provider='{"name":"k8s.io"}' \
  --image-repo "${IMAGE_REPO}" --image-tag "${SUBSTRATE_VERSION}"

echo "==> Slimming the cluster"
# Prints the image IDs the matching pods run, such as
# docker.io/amazon/aws-cli@sha256:..., one per line.
pod_image_ids() {
  kubectl get pods "$@" \
    -o jsonpath='{range .items[*].status.containerStatuses[*]}{.imageID}{"\n"}{end}' | sort -u
}
if [[ "${WITH_OBSERVABILITY}" != "1" ]]; then
  # Turn telemetry export off, so nothing retries the missing collector. Logs
  # still go to the console. ate-controller passes the ATE_WORKER_ values to
  # worker pods, which is why this runs before the demo is deployed.
  kubectl -n ate-system patch configmap ate-otel-config --type merge -p '{"data": {
    "OTEL_EXPORTER_OTLP_ENDPOINT": "",
    "OTEL_TRACES_EXPORTER": "none",
    "OTEL_METRICS_EXPORTER": "none",
    "OTEL_LOGS_EXPORTER": "console",
    "ATE_WORKER_OTEL_TRACES_EXPORTER": "none",
    "ATE_WORKER_OTEL_METRICS_EXPORTER": "none",
    "ATE_WORKER_OTEL_LOGS_EXPORTER": "console"}}'
  kubectl delete namespace otel-system
fi
# The second replicas only matter for availability on a real cluster. Substrate
# no longer installs ate-idp-server, and currently ships every ate-system
# deployment at one replica already, so this is belt and braces.
kubectl -n ate-system scale deployment ate-api-server --replicas=1
# The bucket-init job ran once at install.
kubectl -n ate-system delete job rustfs-bucket-init --cascade=foreground
# Pods read ate-otel-config only when they start.
kubectl -n ate-system rollout restart deployment
kubectl -n ate-system rollout restart daemonset
for w in $(kubectl -n ate-system get deployment,daemonset -o name); do
  kubectl -n ate-system rollout status "${w}" --timeout=5m
done

SUBSTRATE_REV="${SUBSTRATE_VERSION}"

echo "==> Installing boot service"
for f in ate-ctr ate-mac-boot.sh ate-mac-boot.service wait-online-any.conf; do
  limactl copy "${ROOT}/guest/${f}" "${VM}:/tmp/${f}"
done
limactl shell --workdir / "${VM}" sudo bash -c '
  set -o errexit
  install -m 0755 /tmp/ate-ctr /usr/local/bin/ate-ctr
  install -m 0755 /tmp/ate-mac-boot.sh /usr/local/bin/ate-mac-boot
  install -m 0644 /tmp/ate-mac-boot.service /etc/systemd/system/ate-mac-boot.service
  install -D -m 0644 /tmp/wait-online-any.conf /etc/systemd/system/systemd-networkd-wait-online.service.d/any.conf
  systemctl daemon-reload
  systemctl enable ate-mac-boot.service
'
docker update --restart=no kind-control-plane kind-registry >/dev/null

server="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
API_PORT="${server##*:}"
kubectl config rename-context kind-kind ate-mac >/dev/null
printf 'API_PORT=%s\nSUBSTRATE_REV=%s\nIMAGE_ID=%s\n' "${API_PORT}" "${SUBSTRATE_REV}" \
  "$(date -u +%Y%m%dT%H%M%SZ)" > "${BUILD}/image.env"

echo "==> Removing build leftovers"
# The probe's busybox and anything else the VM's docker holds. Only the kind
# node and registry images are in use.
docker builder prune --all --force
docker image prune --all --force
# Pod logs from the install, and the space etcd freed but still holds.
docker exec kind-control-plane sh -c '
  find /var/log/pods -name "*.log" -exec truncate -s 0 {} +
  crictl exec "$(crictl ps -q --name "^etcd$")" etcdctl --endpoints=https://127.0.0.1:2379 \
    --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
    --key=/etc/kubernetes/pki/etcd/server.key defrag
'

echo "==> Removing the Substrate images from the node"
# The image carries the cluster's state but not the images its workloads run:
# the node pulls those from ${IMAGE_REPO} when the app first starts the
# cluster, which is why the first start needs a network. What stays is what
# kubeadm and kind run in kube-system and local-path-storage, so the control
# plane starts without a registry.
keep="$({ pod_image_ids -n kube-system; pod_image_ids -n local-path-storage; } | grep . || true)"
# Nothing may run from an image while it is removed. kubelet is stopped so it
# doesn't recreate the pods, and starts again with the node on the next boot.
docker exec kind-control-plane sh -c 'systemctl stop kubelet && crictl rmp --force --all'
remove="$(docker exec kind-control-plane crictl images -o json | KEEP="${keep}" python3 -c '
import json, os, sys
keep = {r.split("@")[-1] for r in os.environ["KEEP"].split()}
for img in json.load(sys.stdin)["images"]:
    refs = {d.split("@")[-1] for d in img.get("repoDigests", [])} | {img["id"]}
    if not img.get("pinned") and not refs & keep:
        print(img["id"])
')"
if [[ -n "${remove}" ]]; then
  # shellcheck disable=SC2086
  docker exec kind-control-plane crictl rmi ${remove}
fi
left="$(docker exec kind-control-plane crictl images)"
echo "${left}"
if grep -qF "${IMAGE_REPO}" <<<"${left}"; then
  echo "error: images from ${IMAGE_REPO} are still on the node" >&2
  exit 1
fi

# The VM needs no hardware firmware, kernel headers, docs or other locales.
limactl shell --workdir / "${VM}" sudo bash -c '
  set -o errexit
  export DEBIAN_FRONTEND=noninteractive
  apt-get purge -y "linux-headers-*"
  if dpkg -s snapd >/dev/null 2>&1; then apt-get purge -y snapd; fi
  rm -rf /var/lib/snapd /snap
  if dpkg -s linux-firmware >/dev/null 2>&1; then apt-get purge -y linux-firmware; fi
  apt-get clean
  rm -rf /var/lib/apt/lists/*
  printf "%s\n" "path-exclude=/usr/share/doc/*" "path-exclude=/usr/share/man/*" \
    "path-exclude=/usr/share/locale/*" "path-include=/usr/share/locale/en*" \
    > /etc/dpkg/dpkg.cfg.d/01-ate-mac-slim
  rm -rf /usr/share/doc/* /usr/share/man/*
  find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name "en*" -exec rm -rf {} +
  journalctl --vacuum-size=1M
'

echo "==> Exporting disk"
limactl shell --workdir / "${VM}" sudo fstrim -av
limactl stop "${VM}"
rm -f "${BUILD}/substrate.qcow2"
# qemu-img runs in a throwaway VM that mounts build/ at the same path.
limactl delete --force "${CONVERT_VM}" >/dev/null 2>&1 || true
limactl start --name="${CONVERT_VM}" --tty=false \
  --set ".mounts = [{\"location\": \"${BUILD}\", \"writable\": true}]" \
  "${ROOT}/lima/convert.yaml"
limactl shell --workdir / "${CONVERT_VM}" \
  qemu-img convert -p -c -O qcow2 "${LIMA_HOME}/${VM}/disk" "${BUILD}/substrate.qcow2"
limactl delete --force "${CONVERT_VM}"

if [[ "${KEEP_VM}" != "1" ]]; then
  limactl delete "${VM}"
fi

echo "==> Splitting the image for download"
IMAGE_ID="$(sed -n 's/^IMAGE_ID=//p' "${BUILD}/image.env")"
if [[ -z "${IMAGE_BASE_URL}" ]]; then
  origin="$(git -C "${ROOT}" remote get-url origin | sed -E 's#^(git@github.com:|https://github.com/)##; s#\.git$##')"
  IMAGE_BASE_URL="https://github.com/${origin}/releases/download/image-${IMAGE_ID}"
fi
rm -rf "${BUILD}/image-parts"
mkdir -p "${BUILD}/image-parts"
# BSD split has no numeric suffixes on older macOS, so python does it.
python3 - "${BUILD}/substrate.qcow2" "${BUILD}/image-parts" "${IMAGE_PART_SIZE}" "${BUILD}/image.env" "${IMAGE_BASE_URL}" <<'PY'
import hashlib, sys
src, out, part, env, url = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
h, total, parts = hashlib.sha256(), 0, 0
with open(src, "rb") as f:
    while True:
        data = f.read(part)
        if not data:
            break
        with open(f"{out}/substrate.qcow2.{parts:02d}", "wb") as p:
            p.write(data)
        h.update(data)
        total += len(data)
        parts += 1
with open(env, "a") as e:
    e.write(f"IMAGE_URL={url}\nIMAGE_PARTS={parts}\nIMAGE_PART_SIZE={part}\nIMAGE_SIZE={total}\nIMAGE_SHA256={h.hexdigest()}\n")
PY

echo "==> Done: ${BUILD}/substrate.qcow2 (Substrate ${SUBSTRATE_REV}, API port ${API_PORT})"
