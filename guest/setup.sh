#!/usr/bin/env bash
set -euo pipefail
cd /opt/ate-mac
source setup.env
export PATH="/usr/local/bin:${PATH}"
export KUBECONFIG=/opt/ate-mac/kubeconfig
stage="${1:?setup stage required}"

status() {
  printf 'ATE_STATUS\t%s\n' "$*"
}

download() {
  local url="$1" sha="$2" dest="$3" name="$4"
  mkdir -p /var/cache/ate-mac
  local cached="/var/cache/ate-mac/${sha}"
  status "checking the ${name} download cache"
  if ! echo "${sha}  ${cached}" | sha256sum --check --status 2>/dev/null; then
    if ! python3 /opt/ate-mac/download-progress.py "${name}" "${cached}.partial" \
      curl -fLsS --connect-timeout 30 --speed-limit 1024 --speed-time 60 --retry 3 -C - -o "${cached}.partial" "${url}"; then
      # Retry without Range support. Never accept an unchecked download.
      rm -f "${cached}.partial"
      status "retrying the ${name} download without resume"
      python3 /opt/ate-mac/download-progress.py "${name}" "${cached}.partial" \
        curl -fLsS --connect-timeout 30 --speed-limit 1024 --speed-time 60 --retry 3 -o "${cached}.partial" "${url}"
    fi
    status "verifying the ${name} SHA-256 checksum"
    echo "${sha}  ${cached}.partial" | sha256sum --check --status || {
      rm -f "${cached}.partial"; echo "checksum mismatch: ${url}" >&2; exit 1;
    }
    mv "${cached}.partial" "${cached}"
  else
    status "using the verified cached ${name} download"
  fi
  status "installing ${name}"
  cp "${cached}" "${dest}"
}

case "${stage}" in
tools)
  status "checking Ubuntu prerequisites"
  # Ubuntu supplies curl, iptables and the Python used by status polling.
  command -v iptables >/dev/null && command -v python3 >/dev/null || {
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y iptables python3 ca-certificates
  }
  download "${DOCKER_URL}" "${DOCKER_SHA}" docker.tgz Docker
  status "extracting Docker"
  tar -xzf docker.tgz
  if ! cmp -s docker/dockerd /usr/local/bin/dockerd; then
    systemctl stop docker 2>/dev/null || true
    install -m 0755 docker/* /usr/local/bin/
  fi
  download "${KIND_URL}" "${KIND_SHA}" /usr/local/bin/kind kind
  download "${KUBECTL_URL}" "${KUBECTL_SHA}" /usr/local/bin/kubectl kubectl
  status "configuring Docker and guest tools"
  chmod 0755 /usr/local/bin/kind /usr/local/bin/kubectl
  install -m 0755 ate-ctr /usr/local/bin/ate-ctr
  mkdir -p /etc/docker
  printf '%s\n' '{"features":{"cdi":true,"containerd-snapshotter":true}}' > /etc/docker/daemon.json
  groupadd -f docker
  usermod -aG docker "${GUEST_USER}"
  cat > /etc/systemd/system/docker.service <<'EOF'
[Unit]
Description=Docker
After=network-online.target
Wants=network-online.target
[Service]
Type=notify
ExecStart=/usr/local/bin/dockerd --group=docker
Restart=on-failure
Delegate=yes
LimitNOFILE=infinity
TasksMax=infinity
[Install]
WantedBy=multi-user.target
EOF
  # The already-open SSH session predates supplementary docker membership.
  # Use its primary group so Lima can forward the socket immediately.
  sed -i "s/--group=docker/--group=$(id -gn "${GUEST_USER}")/" /etc/systemd/system/docker.service
  systemctl daemon-reload
  status "starting Docker"
  systemctl enable --now docker
  timeout 120 bash -c 'until docker info >/dev/null 2>&1; do sleep 2; done'
  status "Docker is ready"
  ;;
cluster)
  if ! docker inspect kind-control-plane >/dev/null 2>&1; then
    status "pulling the pinned Kubernetes node image"
    docker pull "${NODE_IMAGE}"
    status "creating the Kubernetes cluster"
    cat > kind.yaml <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
featureGates:
  ClusterTrustBundle: true
  ClusterTrustBundleProjection: true
  PodCertificateRequest: true
runtimeConfig:
  "certificates.k8s.io/v1beta1": "true"
networking:
  apiServerAddress: 127.0.0.1
  apiServerPort: 16443
kubeadmConfigPatches:
- |
  kind: KubeletConfiguration
  serializeImagePulls: false
  maxParallelImagePulls: 4
EOF
    kind create cluster --name kind --image "${NODE_IMAGE}" --config kind.yaml --wait 5m
  else
    # A failed create may leave a container behind. Don't delete it on retry.
    status "resuming the existing Kubernetes node"
    docker start kind-control-plane >/dev/null
  fi
  status "exporting Kubernetes configuration"
  kind export kubeconfig --name kind --kubeconfig "${KUBECONFIG}"
  status "waiting for the Kubernetes node to be ready"
  kubectl wait --for=condition=Ready node --all --timeout=5m
  if ! docker inspect kind-registry >/dev/null 2>&1; then
    status "pulling the pinned registry image"
    docker pull "${REGISTRY_IMAGE}"
    status "starting the local registry"
    docker run -d --name kind-registry --restart=no -p 127.0.0.1:5101:5000 "${REGISTRY_IMAGE}"
  else
    status "starting the existing local registry"
    docker start kind-registry >/dev/null
  fi
  status "configuring registry access and VM boot services"
  if [[ "$(docker inspect -f '{{json .NetworkSettings.Networks.kind}}' kind-registry)" == null ]]; then
    docker network connect kind kind-registry
  fi
  docker exec kind-control-plane mkdir -p /etc/containerd/certs.d/localhost:5101
  printf '[host."http://kind-registry:5000"]\n' |
    docker exec -i kind-control-plane cp /dev/stdin /etc/containerd/certs.d/localhost:5101/hosts.toml
  docker update --restart=no kind-control-plane kind-registry >/dev/null
  install -m 0755 ate-mac-boot.sh /usr/local/bin/ate-mac-boot
  install -m 0644 ate-mac-boot.service /etc/systemd/system/
  install -D -m 0644 wait-online-any.conf /etc/systemd/system/systemd-networkd-wait-online.service.d/any.conf
  systemctl daemon-reload
  systemctl enable ate-mac-boot
  /usr/local/bin/ate-mac-boot
  ;;
substrate)
  status "deploying Substrate services and pulling release images"
  cd assets
  NO_DEV_ENV=1 VERSION="${SUBSTRATE_VERSION}" python3 /opt/ate-mac/workload-progress.py \
    ./bin/ate-setup deploy ate-system --kind \
    --sandbox-classes=gvisor --image-repo "${IMAGE_REPO}" --image-tag "${SUBSTRATE_VERSION}" \
    --ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client \
    --credential-provider='{"name":"k8s.io"}' --rollout-timeout=5m
  status "applying the laptop configuration"
  # Retain the existing laptop profile without installing a demo.
  kubectl -n ate-system patch configmap ate-otel-config --type merge -p '{"data":{
    "OTEL_EXPORTER_OTLP_ENDPOINT":"","OTEL_TRACES_EXPORTER":"none","OTEL_METRICS_EXPORTER":"none",
    "OTEL_LOGS_EXPORTER":"console","ATE_WORKER_OTEL_TRACES_EXPORTER":"none",
    "ATE_WORKER_OTEL_METRICS_EXPORTER":"none","ATE_WORKER_OTEL_LOGS_EXPORTER":"console"}}'
  kubectl delete namespace otel-system --ignore-not-found
  kubectl -n ate-system scale deployment ate-api-server --replicas=1
  if kubectl -n ate-system get deployment ate-idp-server >/dev/null 2>&1; then
    kubectl -n ate-system scale deployment ate-idp-server --replicas=1
  fi
  kubectl -n ate-system delete job rustfs-bucket-init --ignore-not-found
  kubectl -n ate-system rollout restart deployment
  kubectl -n ate-system rollout restart daemonset
  for w in $(kubectl -n ate-system get deployment,daemonset,statefulset -o name); do
    status "waiting for ${w} to finish rolling out"
    kubectl -n ate-system rollout status "${w}" --timeout=5m
  done
  touch /opt/ate-mac/installed
  ;;
verify)
  status "checking Docker"
  docker info >/dev/null
  deadline=$((SECONDS + 600))
  status "waiting for the Kubernetes API"
  until kubectl --request-timeout=20s get --raw=/readyz; do
    ((SECONDS < deadline)) || { echo "Kubernetes API readiness timed out" >&2; exit 1; }
    sleep 3
  done
  deadline=$((SECONDS + 600))
  status "waiting for Substrate workloads"
  # kubectl wait --all can retain pods deleted by a rollout and wait forever
  # for their Ready condition. Re-evaluate the current, non-deleting pods.
  until kubectl --request-timeout=20s -n ate-system get pods -o json | python3 /opt/ate-mac/pods-ready.py; do
    ((SECONDS < deadline)) || { echo "Substrate readiness timed out" >&2; exit 1; }
    sleep 3
  done
  ;;
*)
  echo "unknown setup stage: ${stage}" >&2; exit 1;;
esac
