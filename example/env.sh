# Source this to use guest kubectl and the app's downloaded host kubectl-ate.
# ATE_MAC_STATE overrides the app state directory (default ~/.ate-mac).
ATE_MAC_STATE="${ATE_MAC_STATE:-${HOME}/.ate-mac}"
if [[ ! -r "${ATE_MAC_STATE}/tools-path" ]]; then
  echo "error: no app tools-path in ${ATE_MAC_STATE}; start Substrate and finish setup" >&2
  return 1
fi
ATE_MAC_STATE="$(cd "${ATE_MAC_STATE}" && pwd)" || return 1
ATE_MAC_TOOLS="$(cat "${ATE_MAC_STATE}/tools-path")"
ATE_MAC_LIMACTL="${ATE_MAC_TOOLS}/lima/bin/limactl"
ATE_MAC_CLIENT="${ATE_MAC_TOOLS}/bin/kubectl-ate"
if [[ ! -x "${ATE_MAC_LIMACTL}" || ! -x "${ATE_MAC_CLIENT}" || ! -r "${ATE_MAC_STATE}/kubeconfig" ]]; then
  echo "error: app tools or kubeconfig missing; start Substrate and finish setup" >&2
  return 1
fi
export LIMA_HOME="${ATE_MAC_STATE}/lima"
export KUBECONFIG="${ATE_MAC_STATE}/kubeconfig"
SUBSTRATE_VERSION="$(cat "${ATE_MAC_STATE}/substrate-version" 2>/dev/null || true)"
IMAGE_REPO="${IMAGE_REPO:-ghcr.io/agent-substrate/substrate}"

# Lima quotes each argument for the guest shell. Never join arguments ourselves
# or use --sync: stdin carries manifests/build contexts, not a host mount.
guest() {
  LIMA_HOME="${ATE_MAC_STATE}/lima" SSH=/usr/bin/ssh "${ATE_MAC_LIMACTL}" \
    shell --tty=false --start=false --preserve-env=false --workdir / substrate \
    sudo -n env -u DOCKER_CONTEXT -u DOCKER_TLS_VERIFY -u DOCKER_CERT_PATH \
    -u BUILDX_BUILDER PATH=/usr/local/bin:/usr/bin:/bin \
    DOCKER_CONFIG=/var/cache/ate-mac/example/docker \
    DOCKER_HOST=unix:///var/run/docker.sock "$@"
}

kubectl() {
  guest kubectl --kubeconfig=/opt/ate-mac/kubeconfig "$@"
}

# Actor API port-forwards, including proxy's listening socket, belong on the Mac.
kubectl-ate() {
  KUBECONFIG="${ATE_MAC_STATE}/kubeconfig" "${ATE_MAC_CLIENT}" "$@"
}

ate() {
  kubectl-ate "$@" 2> >(grep -v '^Warning: no --token-file' >&2)
}

example_preflight() {
  local status
  if ! status="$(LIMA_HOME="${ATE_MAC_STATE}/lima" "${ATE_MAC_LIMACTL}" \
    list --tty=false --format '{{.Status}}' substrate)"; then
    echo "error: cannot find the app's substrate VM; start Substrate and finish setup" >&2
    return 1
  elif [[ "${status}" != Running ]]; then
    echo "error: the app's substrate VM is not running; start Substrate" >&2
    return 1
  fi
  if ! guest bash -euo pipefail -c '
    test -f /opt/ate-mac/installed
    docker info >/dev/null
    kubectl --kubeconfig=/opt/ate-mac/kubeconfig --request-timeout=20s get --raw=/readyz >/dev/null
    kubectl --kubeconfig=/opt/ate-mac/kubeconfig --request-timeout=20s -n ate-system get pods -o json |
      python3 /opt/ate-mac/pods-ready.py
  '; then
    echo "error: Substrate is not ready; wait for the filled menu-bar icon (see Show Log)" >&2
    return 1
  fi
}
