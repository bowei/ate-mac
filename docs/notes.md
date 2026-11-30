# Random notes

To run an actor, see `example/`. `eval "$(pbpaste)"` after Copy Shell Setup
points `kubectl` and `kubectl-ate` at the cluster.

A watchdog restarts the VM when the guest stops answering commands for a
minute, such as after the Mac sleeps. A cluster that is still starting doesn't
count. If the guest hangs again within ten minutes of a watchdog restart, the
watchdog gives up and the menu suggests Restart or Reset. Its actions go to
`app.log`.

State lives in `~/.ate-mac`: the Lima instance, the kubeconfig and `app.log`.
Quitting the app leaves the VM running. Use Stop and Quit to stop it too.

## How it works

- `app/Resources/dependencies.json` pins releases; `scripts/build-bootstrap.sh`
  builds only the missing upstream Linux installer and packages its assets.
- `guest/setup.sh` installs tools, creates kind, installs Substrate, and
  verifies readiness. Each stage checks actual state; retry never invokes the
  upstream script that deletes and recreates a cluster.
- `guest/` is installed on first run. `ate-ctr` selects the container engine;
  the boot service, stats and the app all call it.
  `ate-mac-boot.service` starts the kind node and then the
  registry on every boot, and restores the sysctls that a node restart loses.
- `app/Resources/ate-mac-stats.py` ships in the app. The app pipes it into the
  guest on every poll to get each pod's health, CPU and memory, and the VM's
  CPU and memory. A pod counts as healthy when Kubernetes reports it Ready and
  the node runs a ready sandbox for it, because right after boot the pod status
  still shows the state from before shutdown.
- `FirstRun.swift` orchestrates setup; `Provisioning.swift` downloads and
  verifies upstream tools in `~/.ate-mac/cache`, installs host tools under
  a versioned `~/.ate-mac/tools` directory, and reuses verified caches.
- `SetupStatus.swift` combines stages with curated live details. Guest helpers
  emit `ATE_STATUS` records; narrow adapters handle Lima, kind, Docker and
  installer output. The app coalesces updates every 250 ms and ignores old-stage
  callbacks after a stage change, pause or completion. Transfer bytes are
  measured; no percentage is shown without a known total.
- `lima/runtime.yaml.tmpl` creates a VM from the upstream Ubuntu image. It
  forwards only the kube API server port and the Docker socket
  (`~/.ate-mac/lima/substrate/sock/docker.sock`).
- The app shells out to the downloaded `limactl` with `LIMA_HOME=~/.ate-mac/lima`,
  so it never touches your own Lima instances.

The app icon is `ate-logo-with-border.png`, from the Substrate logo, Yolo the
octopus by Nan Hockin. The logo is licensed under Apache-2.0 or CC-BY-4.0; see
`logo/LICENSE` in the Substrate repository.

The kind certificates are generated per installation, not at release-build
time. They still have Kubernetes' normal expiry and rotation requirements.

For the opt-in integration test, first `make app`, then:
`ATE_MAC_INTEGRATION_ROOT="$PWD" swift test --package-path app --filter ProvisioningTests`.
It downloads real dependencies and provisions `build/first-run-validation`,
using the local verified bootstrap cache until that release is published.
It stops the test VM after checking a restart; delete that dedicated instance
with its downloaded limactl and `LIMA_HOME` if no longer needed.
Add `ATE_MAC_RESET_VALIDATION=1` to recreate that test VM first, retaining
verified host caches while checking fresh credentials and pause/resume.
