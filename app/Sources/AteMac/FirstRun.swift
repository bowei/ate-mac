import Foundation
import Darwin

/// Provision an ordinary upstream Ubuntu VM, without exporting or distributing
/// a custom disk. A retry inspects the guest before it resumes installation.
@MainActor
struct FirstRun {
    let paths: Paths
    var lima: Lima { Lima(paths: paths) }

    private func check(_ result: CommandResult, _ stage: String) throws {
        guard result.status == 0 else { throw Failure("\(stage) failed; see Show Log and retry") }
    }

    func prepareTools(_ manifest: DependencyManifest,
                      stage: @MainActor (String) throws -> Void,
                      detail: @MainActor () -> StatusUpdate = { { _ in } },
                      complete: @MainActor (SetupStep) -> Void = { _ in }) async throws {
        let fm = FileManager.default
        let prefix = paths.tools.appendingPathComponent("lima")
        let marker = paths.tools.appendingPathComponent("ready")
        try paths.tools.path.write(to: paths.state.appendingPathComponent("tools-path"),
                                   atomically: true, encoding: .utf8)
        try manifest.substrateVersion.write(to: paths.state.appendingPathComponent("substrate-version"),
                                            atomically: true, encoding: .utf8)
        if fm.fileExists(atPath: marker.path),
           fm.isExecutableFile(atPath: paths.limactl.path),
           fm.isExecutableFile(atPath: paths.kubectlAte.path) {
            complete(.lima)
            complete(.client)
            return
        }

        try stage(SetupStep.lima.rawValue)
        let limaDetail = detail()
        let archive = try await VerifiedDownload.fetch(manifest.lima, cache: paths.cache, log: paths.log,
                                                      status: limaDetail)
        limaDetail("extracting Lima tools")
        try fm.createDirectory(at: prefix, withIntermediateDirectories: true)
        try await check(Command.run(URL(fileURLWithPath: "/usr/bin/tar"),
                                    ["-xzf", archive.path, "-C", prefix.path], log: paths.log), "extract Lima")
        limaDetail("signing the Lima executable")
        try await check(Command.run(URL(fileURLWithPath: "/usr/bin/codesign"),
                                    ["--force", "--sign", "-", "--entitlements",
                                     paths.resources.appendingPathComponent("limactl.entitlements").path,
                                     paths.limactl.path], log: paths.log), "sign Lima")
        limaDetail("checking the Lima executable")
        try await check(lima.run(["--version"]), "launch Lima")
        complete(.lima)

        try stage(SetupStep.client.rawValue)
        let clientDetail = detail()
        let binary = try await VerifiedDownload.fetch(manifest.kubectlAte, cache: paths.cache, log: paths.log,
                                                     status: clientDetail)
        clientDetail("installing and signing kubectl-ate")
        try fm.createDirectory(at: paths.binDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: paths.kubectlAte)
        try fm.copyItem(at: binary, to: paths.kubectlAte)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.kubectlAte.path)
        try await check(Command.run(URL(fileURLWithPath: "/usr/bin/codesign"),
                                    ["--force", "--sign", "-", paths.kubectlAte.path], log: paths.log),
                        "sign kubectl-ate")
        clientDetail("checking kubectl-ate")
        try await check(Command.run(paths.kubectlAte, ["--version"], log: paths.log), "launch kubectl-ate")
        try Data().write(to: marker)
        complete(.client)
    }

    func create(_ manifest: DependencyManifest, cpus: Int, memory: Int, disk: Int,
                onOutput: StatusUpdate? = nil) async throws {
        let identity = try DependencyManifest.load(paths.dependencies).1
        try identity.write(to: paths.setupIdentity, atomically: true, encoding: .utf8)
        let hostPort = try availablePort()
        try String(hostPort).write(to: paths.apiPort, atomically: true, encoding: .utf8)
        var template = try String(contentsOf: paths.template, encoding: .utf8)
        for (key, value) in [
            "@UBUNTU_URL@": manifest.ubuntu.url.absoluteString,
            "@UBUNTU_SHA@": manifest.ubuntu.sha256,
            "@CPUS@": String(cpus), "@MEMORY@": "\(memory)GiB", "@DISK@": "\(disk)GiB",
            "@HOST_PORT@": String(hostPort),
        ] {
            template = template.replacingOccurrences(of: key, with: value)
        }
        try template.write(to: paths.renderedTemplate, atomically: true, encoding: .utf8)
        try await check(lima.run(["create", "--tty=false", "--name", Lima.instance,
                                  paths.renderedTemplate.path], onOutput: onOutput), "create VM")
    }

    func provision(_ manifest: DependencyManifest, identity: String,
                   stage: @MainActor (String) throws -> Void,
                   detail: @MainActor () -> StatusUpdate = { { _ in } },
                   complete: @MainActor (SetupStep) -> Void = { _ in }) async throws {
        let fm = FileManager.default
        // Legacy VMs already hold an installation and their own boot service.
        // Do not touch them; an explicit Reset opts into the new setup.
        if !fm.fileExists(atPath: paths.setupIdentity.path) { return }
        if !fm.fileExists(atPath: paths.installedImage.path),
           let previous = try? String(contentsOf: paths.setupIdentity, encoding: .utf8),
           previous != identity {
            throw Failure("unfinished setup uses different dependencies; Reset explicitly to use this release")
        }

        let installed = await lima.guest(["test", "-f", "/opt/ate-mac/installed"], timeout: 20)
        if installed.status == 0 {
            for step in [SetupStep.installer, .tools, .cluster, .substrate] { complete(step) }
            try stage(SetupStep.readiness.rawValue)
            detail()("updating boot and readiness helpers")
            try await check(lima.run(["copy", paths.resources.appendingPathComponent("guest/ate-mac-boot.sh").path,
                                      "\(Lima.instance):/tmp/ate-boot.sh"]), "copy boot helper")
            try await check(lima.guest(["install", "-m", "0755", "/tmp/ate-boot.sh",
                                        "/usr/local/bin/ate-mac-boot"], timeout: 20), "update boot helper")
            try await check(lima.run(["shell", "--workdir", "/", Lima.instance, "sudo",
                                      "/usr/local/bin/ate-mac-boot"], timeout: 150,
                                    onOutput: SetupMessage.output(detail())), "start Kubernetes")
            try await check(lima.run(["copy", paths.resources.appendingPathComponent("guest/setup.sh").path,
                                      "\(Lima.instance):/tmp/ate-verify.sh"]), "copy readiness script")
            try await check(lima.guest(["install", "-m", "0755", "/tmp/ate-verify.sh",
                                        "/opt/ate-mac/setup.sh"], timeout: 20), "update readiness script")
            try await check(lima.run(["copy", paths.resources.appendingPathComponent("guest/pods-ready.py").path,
                                      "\(Lima.instance):/tmp/pods-ready.py"]), "copy readiness helper")
            try await check(lima.guest(["install", "-m", "0644", "/tmp/pods-ready.py",
                                        "/opt/ate-mac/pods-ready.py"], timeout: 20), "update readiness helper")
            try await check(lima.run(["shell", "--workdir", "/", Lima.instance, "sudo",
                                      "/opt/ate-mac/setup.sh", "verify"], timeout: 1260,
                                    onOutput: SetupMessage.output(detail())), "verify installation")
            detail()("exporting Kubernetes credentials")
            try await exportKubeconfig()
            if !fm.fileExists(atPath: paths.installedImage.path) {
                try identity.write(to: paths.installedImage, atomically: true, encoding: .utf8)
            }
            complete(.readiness)
            complete(.finalize)
            return
        }

        try identity.write(to: paths.setupIdentity, atomically: true, encoding: .utf8)
        try stage(SetupStep.installer.rawValue)
        let installerDetail = detail()
        let bootstrap = try await VerifiedDownload.fetch(manifest.bootstrap, cache: paths.cache, log: paths.log,
                                                        status: installerDetail)
        installerDetail("copying the installer into the VM")
        try await check(lima.run(["copy", bootstrap.path, "\(Lima.instance):/tmp/ate-bootstrap.tar.gz"]),
                        "copy installer")
        let guestUser = await lima.run(["shell", "--workdir", "/", Lima.instance, "id", "-un"],
                                       logOutput: false)
        guard guestUser.status == 0 else { throw Failure("cannot identify the guest user") }
        let env = manifest.guestEnvironment
            + "GUEST_USER=\(DependencyManifest.quote(guestUser.output.trimmingCharacters(in: .whitespacesAndNewlines)))\n"
        let envURL = paths.state.appendingPathComponent("setup.env")
        try env.write(to: envURL, atomically: true, encoding: .utf8)
        try await check(lima.run(["copy", envURL.path, "\(Lima.instance):/tmp/ate-setup.env"]), "copy settings")
        for name in ["setup.sh", "pods-ready.py", "download-progress.py", "workload-progress.py", "ate-ctr", "ate-mac-boot.sh", "ate-mac-boot.service", "wait-online-any.conf"] {
            try await check(lima.run(["copy", paths.resources.appendingPathComponent("guest/\(name)").path,
                                      "\(Lima.instance):/tmp/\(name)"]), "copy \(name)")
        }
        installerDetail("extracting the installer and installing setup helpers")
        let install = """
        set -eu
        mkdir -p /opt/ate-mac/assets
        tar -xzf /tmp/ate-bootstrap.tar.gz -C /opt/ate-mac/assets
        cp /tmp/ate-setup.env /opt/ate-mac/setup.env
        for f in setup.sh pods-ready.py download-progress.py workload-progress.py ate-ctr ate-mac-boot.sh ate-mac-boot.service wait-online-any.conf; do
          cp "/tmp/$f" "/opt/ate-mac/$f"
        done
        chmod 0755 /opt/ate-mac/setup.sh
        """
        try await check(lima.run(["shell", "--workdir", "/", Lima.instance, "sudo", "bash", "-s"],
                                  input: Data(install.utf8)), "install setup scripts")
        complete(.installer)
        for (name, step) in [
            ("tools", SetupStep.tools),
            ("cluster", .cluster),
            ("substrate", .substrate),
            ("verify", .readiness),
        ] {
            try stage(step.rawValue)
            try await check(lima.run(["shell", "--workdir", "/", Lima.instance, "sudo",
                                      "/opt/ate-mac/setup.sh", name], timeout: 1800,
                                    onOutput: SetupMessage.output(detail())), step.rawValue)
            complete(step)
        }
        try stage(SetupStep.finalize.rawValue)
        detail()("exporting Kubernetes credentials")
        try await exportKubeconfig()
        try identity.write(to: paths.installedImage, atomically: true, encoding: .utf8)
        complete(.finalize)
    }

    private func exportKubeconfig() async throws {
        let result = await lima.guest(["cat", "/opt/ate-mac/kubeconfig"], timeout: 20)
        try check(result, "export kubeconfig")
        // kind generates credentials unique to this VM, not a release-wide key.
        let port = (try? String(contentsOf: paths.apiPort, encoding: .utf8)) ?? "16443"
        try result.output.replacingOccurrences(of: "kind-kind", with: "ate-mac")
            .replacingOccurrences(of: "https://127.0.0.1:16443", with: "https://127.0.0.1:\(port)")
            .write(to: paths.kubeconfig, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: paths.kubeconfig.path)
    }

    private func availablePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("cannot allocate Kubernetes API port") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw Failure("cannot allocate Kubernetes API port") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard result == 0 else { throw Failure("cannot determine Kubernetes API port") }
        return UInt16(bigEndian: address.sin_port)
    }
}
