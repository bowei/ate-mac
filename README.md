# ate-mac

[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](https://opensource.org/licenses/Apache-2.0)

![ate-mac DMG finder window](ate-mac-finder.png)

A personal, experimental macOS menu-bar app for running Agent Substrate locally.

## Install and run

Requires Apple Silicon, macOS 14 or newer, and internet access for first-run
setup. No host Docker, kubectl, Lima or Homebrew installation is needed.

1. Download the Apple Silicon DMG from the
   [latest release](https://github.com/bowei/ate-mac/releases/latest).
2. Open the DMG and drag `Substrate.app` into Applications.
3. Open Substrate. It is ad-hoc signed, not notarized: if macOS blocks it,
   right-click and choose Open, or approve it in System Settings > Privacy &
   Security.
4. Click **Start** in the main window. Wait for setup to complete and the
   menu-bar icon to fill in before using Substrate.

Click the menu-bar icon to reopen the main window. Start, Stop and Restart
are in the lower-left menu. Use **Pause Setup** to pause setup, **Start** to
resume or retry, and **Show Log** to troubleshoot failures.

Use **Settings** to adjust resources. Apply CPU or memory changes with Stop
followed by Start. Disk-size changes require **Reset**, which deletes the VM
and all cluster data. Installing a newer app alone does not reset the VM.

For detailed application behavior and architecture, see
[design.md](docs/design.md).

## Actor example

See the [hello-world Actor example](example/README.md) to build and run your
own actor without installing Docker on your Mac.

## Uninstall

1. Stop the VM and quit Substrate. When the VM is running, right-click the
   menu-bar icon and choose **Stop and Quit**, or use **Stop**, wait for it to
   finish, then **Quit**. Closing the window or choosing Quit alone does not
   stop the VM. Wait for any active setup stage to finish before stopping it.
2. Move `Substrate.app` from Applications to the Trash.
3. Remove `~/.ate-mac`. Deleting the app alone leaves this state directory
   behind.

For incomplete setup, choose **Pause Setup** and wait for the current stage
to finish. If a VM was already created but the app does not offer Stop, stop
it with the downloaded Lima before removing state:

```sh
LIMA_HOME="$HOME/.ate-mac/lima" \
  "$(cat "$HOME/.ate-mac/tools-path")/lima/bin/limactl" stop substrate
```

**Removing `~/.ate-mac` permanently deletes the VM, cluster data, actors,
snapshots, container images, downloaded tools, caches, credentials and logs.**
After the VM is stopped and the app has quit, use Finder's Go to Folder to
locate `~/.ate-mac` and move it to the Trash, or run:

```sh
rm -rf -- "$HOME/.ate-mac"
```

To also remove saved CPU, memory and disk preferences, window positions and
macOS window-restoration state:

```sh
defaults delete dev.ate.mac
rm -rf -- "$HOME/Library/Saved Application State/dev.ate.mac.savedState"
```

If the preferences domain does not exist, there are no saved preferences to remove.
Remove any `KUBECONFIG` or `PATH` exports pointing into `.ate-mac` that you
added to your shell configuration with Copy Shell Setup. Leave unrelated
`~/.kube` and `~/.lima` directories intact.

## Build

Needs Go, git, python3, Xcode and internet access. Host Docker, kubectl and
Lima are not required.

```sh
make                   # builds build/Substrate.app and build/Substrate.dmg
make test              # Swift and Python unit tests; no VM needed
make publish-bootstrap # publishes/verifies the installer bundle; needs gh
```

Before distributing a build that references a new installer bootstrap bundle,
publish it with `make publish-bootstrap`. Existing content-addressed bundles
need not be republished.

The DMG build scripts Finder to lay out the window, so macOS may ask once to
let your terminal control Finder. Eject any mounted volume named Substrate
before building.