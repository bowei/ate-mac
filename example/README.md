# Example: a hello-world actor from a Dockerfile

This builds a small HTTP server from `hello/Dockerfile` and runs it as a
Substrate actor on the Substrate app's cluster. It only needs the app running,
with setup complete and the icon filled in. No host Docker, kubectl, Lima, or
Substrate checkout is needed. The first build needs a network to download the
checksum-pinned Linux ARM64 Buildx plugin and pull build/worker images.
The commands below assume the repository root. From inside `example/`, use
`./run.sh`, `source ./env.sh`, and `./cleanup.sh` instead.

```sh
example/run.sh
```

Then talk to the actor:

```sh
source example/env.sh
kubectl-ate proxy actor hello-1 -a ate-hello   # serves localhost:8000 on the Mac
curl http://localhost:8000                     # in another terminal
# Hello, world from actor! (request 1)
```

The actor serves plain HTTP, not HTTPS. The proxy's connection to the router
uses TLS internally, but it forwards raw TCP to the actor's HTTP port.

Suspend it, then send another request. The request wakes the actor, and the
count continues, because the template snapshots process memory:

```sh
source example/env.sh                         # in another terminal
kubectl-ate suspend actor hello-1 -a ate-hello
curl http://localhost:8000
# Hello, world from actor! (request 2)
```

Edit `hello/main.go` and run `run.sh` again to rebuild. Templates can't be
changed, so the script deletes and recreates the template and the actor.

Clean up with `example/cleanup.sh`. It deletes the actor, the template, the
atespace and the namespace, including its worker pool and pods. Buildx and
image/build caches remain in the VM for reuse; Reset deletes those guest caches.

For a non-default app state, use
`ATE_MAC_STATE="/path/with spaces/state" example/run.sh`
(and the same override for cleanup or before sourcing `env.sh`).
The scripts use only that state's `tools-path`, `lima/substrate` instance and
kubeconfig; they never start, create or reset a VM.

## Files

- `hello/main.go`, `hello/Dockerfile`: the actor. It's a static Go binary on
  an empty image that listens on port 80, which is the port `kubectl-ate proxy`
  forwards to. It serves `/readyz` for the wakeup probe.
- `workerpool.yaml`: the Kubernetes side. It holds the `ate-hello` namespace and
  a `WorkerPool` with one gVisor worker, labelled `workload: hello`.
- `actor-template.yaml`: the Substrate side. It holds the `hello`
  ActorTemplate in the `ate-hello` atespace, which picks workers by that label.
  It isn't a Kubernetes object: `kubectl-ate create actor-template -f` creates
  it through the Substrate API.
- `env.sh`: resolves the app-managed tools, provides a guest `kubectl` shell
  function, and routes `kubectl-ate` to the downloaded Mac client.
- `build-dependencies.sh`: pins the example-only Buildx release URL and SHA-256.
- `build-hello.sh`: builds in the guest with the Docker engine's default builder.
- `run.sh`, `cleanup.sh`: the steps below.

## What run.sh does

1. Checks that the app's VM, Docker and Substrate workloads are ready. Streams
   `hello/` as a tar through `limactl shell` into a private guest build directory,
   without host mounts. Installs/verifies Buildx, then uses
   `docker buildx build --builder default --load` and pushes to the guest's
   localhost registry. Temporary contexts/downloads are removed on success or
   failure; the verified plugin and Docker engine build cache remain for reruns.
2. Turns the tag into a digest reference (`localhost:5101/hello@sha256:...`),
   because templates require one.
3. Pulls the release's `ateworker-gvisor` image with guest Docker and resolves
   its digest with Docker inspect. Applies `workerpool.yaml` and waits for the
   worker to start. All Kubernetes commands run in the guest with
   `/opt/ate-mac/kubeconfig`, preserving stdin for manifests.
4. Creates the atespace and the template, and waits for the golden snapshot.
   Substrate boots the template once and snapshots it, and actors start from
   that snapshot.
5. Creates actor `hello-1`. It starts out suspended, and the first request
   resumes it.

## Troubleshooting

After `source example/env.sh`, `kubectl` below is a guest wrapper, not a Mac CLI.
`kubectl-ate` runs on the Mac so actor proxies listen on the Mac's localhost.

- **The worker pod stays Pending.** Check `kubectl -n ate-hello describe pods`.
  If scheduling reports insufficient memory, raise Memory in Settings, then
  use Stop followed by Start to apply it.
- **The proxy says `no ready atenet-router pods`.** Check the router and Envoy
  logs. If the Envoy sidecar remains unready after the router container
  restarts, `kubectl -n ate-system rollout restart deployment/atenet-router`
  may help.
- **No golden snapshot.** Look at the worker with
  `kubectl -n ate-hello logs deployment/hello` and at the template with
  `kubectl-ate get actor-template hello -a ate-hello -o yaml`.

**Connection refused on router port `8444`, followed by a TLS handshake EOF.**
Older default installs may lack the ingress client allowlist, even when the
router pod reports `2/2 Ready`. Check:

```sh
kubectl -n ate-system logs deployment/atenet-router -c atenet-router |
  grep 'No --ingress-allowed-spiffe-ids'
```

If it reports that the router serves no traffic, add the CLI's client identity
to the existing default deployment without resetting the VM:

```sh
kubectl -n ate-system patch deployment atenet-router --type=json \
  -p '[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--ingress-allowed-spiffe-ids=spiffe://cluster.local/ns/ate-system/sa/atenet-client"}]'
kubectl -n ate-system rollout status deployment/atenet-router --timeout=5m
```

The patch rolls the router pod, so restart the local `kubectl-ate proxy` command
afterward. Restarting the unchanged deployment alone does not fix a missing
allowlist. New setups include this identity automatically; an existing VM is
not automatically reconfigured when the app is updated.
