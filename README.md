# ate-mac

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)

![ate-mac DMG finder window](ate-mac-finder.png)

A macOS menu-bar app that runs a local Agent Substrate on kind, inside a Lima
VM it provisions on first run. Personal and experimental. Requires Apple
Silicon and macOS 14 or newer.

Actors run under gVisor. The VM has no nested virtualization, so the microVM
sandbox class is not available.

## Build

Needs Go, git, python3 and Xcode, and a network. Neither the build nor first-run
setup needs Homebrew, Docker, kubectl, or Lima installed on the Mac.

```sh
make                   # builds the bootstrap, app and DMG; never builds a VM
make publish-bootstrap # publishes the small installer bundle; needs gh
make test              # Swift and Python tests; no VM needed
```

`make dmg` scripts Finder to lay out the DMG window, so macOS may ask once to
let your terminal control Finder. Eject any mounted volume named Substrate
first.

`make test` runs the app's unit tests.

The DMG contains only the UI, pinned dependency metadata and setup scripts.
There is no custom VM disk, image export, image splitting or bundled kubeconfig.
`app/Resources/dependencies.json` pins upstream release URLs, SHA-256 checksums,
and the kind/registry image digests. Update that file deliberately to change
dependencies; first run never chooses "latest".

Substrate v1.0.1 publishes container images and `kubectl-ate`, but not an
`ate-setup` binary. `make bootstrap` downloads its pinned source commit, compiles
the Linux ARM64 installer and packages it with its source assets as
`build/bootstrap.tar.gz`. It does not build containers or a VM. The build adds
that bundle's release URL and checksum to `build/dependencies.json`, which goes
into the app. Publish it with `make publish-bootstrap` before distributing the
app. Existing content-addressed bootstrap releases need not be republished.

First-run setup downloads Lima and `kubectl-ate` from their official releases,
plus the pinned installer bootstrap bundle. Lima downloads the pinned Ubuntu
ARM64 cloud image. Inside the VM, setup downloads Docker's versioned static
binaries, kind and kubectl, pulls the pinned
Kubernetes node and registry images, and runs `ate-setup` against the published
Substrate images. No end-user source compilation is needed. The default setup
allows the `kubectl-ate` proxy client's SPIFFE identity
(`spiffe://cluster.local/ns/ate-system/sa/atenet-client`) to reach actors through
the router's authenticated TLS listeners.

Setup slims the cluster for a laptop. It removes kind's observability stack
(the otel collector, Prometheus and Jaeger) and turns telemetry export off,
runs one replica of `ate-api-server` and `ate-idp-server`, and deletes the
bucket-init job once it has run. The counter demo is not installed; `example/`
shows how to run an actor of your own.

## Use

Drag `Substrate.app` to Applications. The app is ad-hoc signed, so the first
time, right-click it and choose Open.

Launching Substrate opens the main status window, not Settings. Click the menu
bar icon to reopen the status window after closing it. While it's open, the app
has a Dock icon and shows up in Cmd-Tab. Right-click the icon for a short menu:
Start or Stop, Restart, Copy Shell Setup, Show Log and Quit. The icon fills in
once every pod in `ate-system` is healthy, and shows a warning triangle when an
action fails.

First start needs a network and displays the current stage with live substatus:
downloaded bytes, cache/checksum checks, VM boot milestones, Kubernetes setup,
and ready/pending workloads. For example, "Creating Kubernetes and downloading
its node image: downloading layer ...". Updates are throttled; Show Log retains
the full command output. Downloads are checksum-verified and cached.
The setup window lists all major steps with read-only checkboxes. A checkbox
is ticked only after that step succeeds (or its existing installation is
confirmed); the active row appends `: <substatus>`. Paused or failed setup
keeps the checklist visible, with unfinished steps unchecked.
After successful setup, the checklist is removed.
Until setup completes, only Overview is selectable; the other sidebar sections
are greyed out. They become available automatically when setup succeeds.
**Pause Setup** pauses after the current
stage; Start resumes. Failed setup can also be retried with Start without
deleting the cluster. The watchdog does not run during setup.

Later starts boot the existing VM without reinstalling it, and work offline
when the required host tools are already cached.
Reset deletes cluster data, reruns setup and keeps verified download caches;
container images may need downloading again. Existing prebuilt-image VMs stay
in place until an explicit Reset. A changed dependency manifest offers the
existing Reset hint, not an automatic destructive upgrade.

The window refreshes every 2 seconds while it's open. Its sections are:

- **Overview**: the VM's CPU, memory and disk use, with a short history chart,
  uptime and the Substrate version. It also shows how many components in each
  group are healthy, the WorkerPools, actor counts, recent warnings, and a
  tile for each Substrate component.
- **Components**, **Workers** and **Kubernetes**: one row per Deployment,
  DaemonSet or StatefulSet, plus pods that nothing owns. Each row shows its
  health, ready replicas, restarts, CPU, memory and age. A component that isn't
  healthy says why, such as which container fails its readiness probe. Select
  a row to see its pods and containers, its warning events and a container's
  logs. Workers also lists the WorkerPools, or shows "No workers" when there
  are no pools or worker components; empty tables are hidden.
- **Actors**: actor templates and actors in every atespace, read through the
  downloaded `kubectl-ate` while the window is open and Substrate is ready.
  Empty tables are hidden; when there are no actors, it shows "No actors".
- **Events**: the last 50 warning events in the cluster.
  Click a row to mark it as read, or use **Mark all as read**. The sidebar badge
  and Overview count only unread warnings from the last hour. Read events stay
  visible; a repeated warning becomes unread again. Read marks survive app
  restarts and do not delete Kubernetes events.

Right-click a worker, worker pool, actor template or actor row and choose
**Delete...** to delete that resource after confirmation. The dialog identifies
its namespace or atespace; failures are shown without stopping the VM.
Managed workers may be recreated by their controller unless you delete their
worker pool. Delete actors using a template before deleting that template.
The actor menu also shows **Suspend** for running actors and **Resume** for
suspended actors; neither is shown during transitions or for other states.

The controls in the lower-left sidebar menu:

- **Start** downloads dependencies and provisions the VM on first use.
- **Restart** stops the VM, forcing it if the guest doesn't shut down, and
  starts it again.
- **Stop** shuts down the VM without deleting its data.
- **Copy Shell Setup** copies the `KUBECONFIG` and `PATH` exports for the
  downloaded `kubectl-ate`. It does not install host `kubectl`; source
  `example/env.sh` to use the guest `kubectl` wrapper without installing one.
- **Show Log** opens the app's log, including setup command output.
- **Pause Setup** pauses after the current stage; Start resumes.
- **Settings** sets CPUs and memory (applied on next start) and disk size
  (applied on next reset). Use Stop followed by Start to apply CPU or memory
  changes; Restart alone retains the VM's existing configuration. The defaults
  are 4 CPUs, 6 GiB of memory and a 40 GiB disk. The disk file only grows as the
  guest uses it.
- **Reset** deletes the VM and provisions a new one with the current setup and
  pinned dependencies. Installing a newer app alone does not reinstall the
  existing cluster. For older installs missing the router ingress allowlist,
  see the non-destructive fix in [example troubleshooting](example/README.md#troubleshooting).

## Actor example

To build and run your own actor from a Dockerfile, see
[`example/`](example/README.md).