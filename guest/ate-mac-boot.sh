#!/usr/bin/env bash
# Starts the kind node and the registry on every boot, in that order. Both have
# their restart policy turned off so the node always gets the first address on
# the kind network, which is the one its certificates and etcd were set up with.
set -o errexit -o nounset -o pipefail

node="kind-control-plane"
registry="kind-registry"

status() {
  printf 'ATE_STATUS\t%s\n' "$*"
}

# A simple systemd service can be "started" before dockerd opens its socket.
status "waiting for Docker"
timeout 120 bash -c 'until ate-ctr info >/dev/null 2>&1; do sleep 2; done'
status "starting the Kubernetes node"
ate-ctr start "${node}"
status "starting the local registry"
ate-ctr start "${registry}"

# A restarted node container gets a fresh network namespace, so sysctls set by
# hack/create-kind-cluster.sh are gone. gVisor pod-to-pod networking needs them.
status "restoring guest networking"
ate-ctr exec "${node}" sysctl -w net.ipv4.conf.all.proxy_arp=1
ate-ctr exec "${node}" sysctl -e -w net.ipv6.conf.all.proxy_ndp=1
