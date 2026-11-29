# ate-mac

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)

![ate-mac DMG finder window](ate-mac-finder.png)

A macOS menu-bar app that runs a local Agent Substrate on kind, inside a Lima
VM it brings along. Personal and experimental. Apple Silicon only.

Actors run under gVisor. The VM has no nested virtualization, so the microVM
sandbox class is not available.

## Build

Needs `limactl`, `kubectl`, Go, git, python3 and Xcode, and a network. No
container CLI on the Mac: the build runs docker inside the VM, so a Mac with
podman, or with nothing at all, builds the image.

```sh
make image          # slow: builds a VM, installs Substrate into it, exports its disk
make publish-image  # uploads the disk image to a GitHub release; needs gh
make dmg            # builds build/Substrate.app and build/Substrate.dmg
```

`make dmg` scripts Finder to lay out the DMG window, so macOS may ask once to
let your terminal control Finder. Eject any mounted volume named Substrate
first.

`make test` runs the app's unit tests.

The DMG holds only the app (about 110 MB). The disk image, about 2 GB, is
published as a GitHub release named `image-<IMAGE_ID>`, in parts of 1000 MiB
since a release asset can't exceed 2 GiB. `make image` splits the image into
`build/image-parts` and records the download URL, part size and SHA-256 in
`build/image.env`, which goes into the app. `make publish-image` uploads the
parts, so run it before you hand out an app built from that `image.env`.
`IMAGE_BASE_URL` overrides where the app downloads from, and `BUNDLE_IMAGE=1
make dmg` bundles the image into the app instead, for a DMG that works offline
once installed.

The Substrate release is pinned in `substrate.version`. `make image` checks
that tag out into `build/substrate`, and `make dmg` downloads the matching
`kubectl-ate` from the GitHub release and checks its SHA-256. Set
`SUBSTRATE_VERSION` to build another release.

`make image` runs the Substrate kind dev flow (`hack/create-kind-cluster.sh`
and `ate-setup deploy ate-system --kind`) against the Docker daemon in a Lima
VM under `build/lima`, installing the release images from
`ghcr.io/agent-substrate/substrate` (`IMAGE_REPO` overrides it). Before it
exports the VM disk as `build/substrate.qcow2`, it removes those images from the
kind node, so the DMG doesn't carry them. The cluster pulls them the first time
the app starts it, which takes a few minutes and needs a network; after that
they are on the VM's disk and it works offline. Reset pulls them again. The
export converts the disk in a second, short-lived Lima VM so the host needs no
qemu. `KEEP_VM=1` keeps the build VM.

The daemon runs in that VM, and so does the `docker` the build calls:
`scripts/shim/docker` goes on `PATH` and forwards each command over `limactl
shell`, which is why the Mac needs no `docker`. The VM mounts nothing from the
Mac, so docker can only be given names, never host paths.

The build slims the cluster for a laptop. It removes kind's observability stack
(the otel collector, Prometheus and Jaeger) and turns telemetry export off,
runs one replica of `ate-api-server` and `ate-idp-server`, and deletes the
bucket-init job once it has run. `WITH_OBSERVABILITY=1` keeps the
observability stack. The counter demo is not installed; `example/` shows how to
run an actor of your own.

## Use

Drag `Substrate.app` to Applications. The app is ad-hoc signed, so the first
time, right-click it and choose Open.

Click the menu bar icon to open the status window. While it's open, the app
has a Dock icon and shows up in Cmd-Tab. Right-click the icon for a short menu:
Start or Stop, Restart, Copy Shell Setup, Show Log and Quit. The icon fills in
once every pod in `ate-system` is healthy, and shows a warning triangle when an
action fails.

The first start needs a network. The app downloads the disk image (about
2 GB) and shows the progress in its status, an interrupted download resumes
when you Start again, and the cluster then pulls the Substrate images from
ghcr.io. The icon fills in once it has. Reset repeats both, since the app
deletes the downloaded image once the VM has been created from it.

The window refreshes every 2 seconds while it's open. Its sections are:

- **Overview**: the VM's CPU, memory and disk use, with a short history chart,
  uptime and the image version. It also shows how many components in each
  group are healthy, the WorkerPools, actor counts, recent warnings, and a
  tile for each Substrate component.
- **Components**, **Workers** and **Kubernetes**: one row per Deployment,
  DaemonSet or StatefulSet, plus pods that nothing owns. Each row shows its
  health, ready replicas, restarts, CPU, memory and age. A component that isn't
  healthy says why, such as which container fails its readiness probe. Select
  a row to see its pods and containers, its warning events and a container's
  logs. Workers also lists the WorkerPools.
- **Actors**: actor templates and actors in every atespace, read through the
  bundled `kubectl-ate` while the window is open and Substrate is ready.
- **Events**: the last 50 warning events in the cluster.

The buttons in the window header and sidebar:

- **Start** creates the VM from the disk image on first use, downloading it first, then boots it.
  On first use the window opens by itself.
- **Copy Shell Setup** copies the `KUBECONFIG` and `PATH` exports for
  `kubectl` and the bundled `kubectl-ate`.
- **Restart** stops the VM, forcing it if the guest doesn't shut down, and
  starts it again.
- **Reset** deletes the VM and recreates it from the disk image. Use it after
  installing a newer build.
- **Settings** sets CPUs and memory (applied on next start) and disk size
  (applied on next reset). The defaults are 4 CPUs, 6 GiB of memory and a
  40 GiB disk. The disk file only grows as the guest uses it.

## Actor example

To build and run your own actor from a Dockerfile, see
[`example/`](example/README.md).