import Foundation
import Testing
@testable import AteMac

struct ProvisioningTests {
    @Test @MainActor
    func cachedToolsCompleteButCancelledOrFailedPreparationDoesNot() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = Paths(resources: dir.appendingPathComponent("resources"), state: dir)
        defer { try? fm.removeItem(at: dir) }
        let artifact = DependencyManifest.Artifact(url: dir.appendingPathComponent("missing"),
                                                   sha256: String(repeating: "0", count: 64))
        let manifest = DependencyManifest(
            schema: 1, substrateVersion: "test", substrateCommit: "test",
            lima: artifact, ubuntu: artifact, docker: artifact, kind: artifact,
            kubectl: artifact, kubectlAte: artifact, bootstrap: artifact,
            nodeImage: "test", registryImage: "test", imageRepo: "test")
        try fm.createDirectory(at: paths.limactl.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: paths.binDir, withIntermediateDirectories: true)
        for file in [paths.limactl, paths.kubectlAte] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let marker = paths.tools.appendingPathComponent("ready")
        try Data().write(to: marker)
        var completed: [SetupStep] = []
        let setup = FirstRun(paths: paths)
        try await setup.prepareTools(manifest, stage: { _ in
            Issue.record("cached tools should not enter a download stage")
        }, complete: { completed.append($0) })
        #expect(completed == [.lima, .client])
        completed = []
        try fm.removeItem(at: marker)
        await #expect(throws: CancellationError.self) {
            try await setup.prepareTools(manifest, stage: { _ in throw CancellationError() },
                                          complete: { completed.append($0) })
        }
        #expect(completed.isEmpty)
        await #expect(throws: Failure.self) {
            try await setup.prepareTools(manifest, stage: { _ in },
                                          complete: { completed.append($0) })
        }
        #expect(completed.isEmpty)
    }

    @Test func emptySubstrateListsAreNotFailedRequests() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = Paths(resources: dir.appendingPathComponent("resources"), state: dir)
        try fm.createDirectory(at: paths.binDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        // Protobuf JSON omits empty repeated fields on a fresh installation.
        try Data("#!/bin/sh\nprintf '{}\\n'\n".utf8).write(to: paths.kubectlAte)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.kubectlAte.path)
        #expect(await AteAPI(paths: paths).actors()?.isEmpty == true)
        #expect(await AteAPI(paths: paths).templates()?.isEmpty == true)
    }

    @Test func verifiesCachedDownloadsAndRejectsCorruption() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source")
        try Data("verified artifact".utf8).write(to: source)
        let sha = try VerifiedDownload.digest(source)
        let artifact = DependencyManifest.Artifact(url: source, sha256: sha)
        let cache = dir.appendingPathComponent("cache")
        let result = try await VerifiedDownload.fetch(artifact, cache: cache, log: dir.appendingPathComponent("log"))
        #expect(try Data(contentsOf: result) == Data(contentsOf: source))
        // A valid cache doesn't need its release URL to remain reachable.
        try fm.removeItem(at: source)
        let updates = StatusMessages()
        #expect(try await VerifiedDownload.fetch(artifact, cache: cache, log: dir.appendingPathComponent("log"),
                                                status: { updates.append($0) }) == result)
        #expect(updates.values == ["checking the download cache", "using the verified cached download"])
        // A crash after the final byte but before the atomic rename is resumable
        // even when the upstream URL is unavailable.
        try fm.moveItem(at: result, to: result.appendingPathExtension("partial"))
        #expect(try await VerifiedDownload.fetch(artifact, cache: cache, log: dir.appendingPathComponent("log")) == result)
        try Data("corrupt".utf8).write(to: result)
        await #expect(throws: (any Error).self) {
            try await VerifiedDownload.fetch(artifact, cache: cache, log: dir.appendingPathComponent("log"))
        }
    }

    @Test func rejectsIncorrectDownloadedChecksum() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source")
        try Data("wrong bytes".utf8).write(to: source)
        let artifact = DependencyManifest.Artifact(url: source, sha256: String(repeating: "0", count: 64))
        await #expect(throws: (any Error).self) {
            try await VerifiedDownload.fetch(artifact, cache: dir.appendingPathComponent("cache"),
                                             log: dir.appendingPathComponent("log"))
        }
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("cache/\(artifact.sha256)").path))
    }

    /// Opt-in integration check: real downloads and setup, in a dedicated
    /// state directory. The bootstrap is cached locally until it is published.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["ATE_MAC_INTEGRATION_ROOT"] != nil))
    @MainActor
    func firstRunAndRestart() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ATE_MAC_INTEGRATION_ROOT"]!)
        let paths = Paths(resources: root.appendingPathComponent("build/Substrate.app/Contents/Resources"),
                          state: root.appendingPathComponent("build/first-run-validation"))
        let fm = FileManager.default
        try fm.createDirectory(at: paths.cache, withIntermediateDirectories: true)
        let (manifest, identity) = try DependencyManifest.load(paths.dependencies)
        let cache = paths.cache.appendingPathComponent(manifest.bootstrap.sha256)
        if !fm.fileExists(atPath: cache.path) {
            try fm.copyItem(at: root.appendingPathComponent("build/bootstrap.tar.gz"), to: cache)
        }
        let setup = FirstRun(paths: paths)
        func stage(_ text: String) { print("First run: \(text)") }
        let updates = StatusMessages()
        func detail() -> StatusUpdate {
            { text in updates.append(text); print("Substatus: \(text)") }
        }
        let output = SetupMessage.output(detail())
        try await setup.prepareTools(manifest, stage: stage, detail: detail)
        let lima = Lima(paths: paths)
        let previousKubeconfig = try? Data(contentsOf: paths.kubeconfig)
        if ProcessInfo.processInfo.environment["ATE_MAC_RESET_VALIDATION"] == "1" {
            if await lima.status() != nil {
                #expect(await lima.run(["delete", "--force", Lima.instance]).status == 0)
            }
            try? fm.removeItem(at: paths.installedImage)
            try? fm.removeItem(at: paths.setupIdentity)
        }
        if await lima.status() == nil {
            try await setup.create(manifest, cpus: 4, memory: 6, disk: 40, onOutput: output)
        }
        #expect(await lima.run(["start", "--tty=false", Lima.instance], onOutput: output).status == 0)
        if await lima.guest(["test", "-f", "/opt/ate-mac/installed"], timeout: 20).status != 0 {
            // Pause after creating kind, then prove retry keeps that node.
            do {
                try await setup.provision(manifest, identity: identity, stage: { text in
                    stage(text)
                    if text == "Installing Substrate and pulling its images" { throw CancellationError() }
                }, detail: detail)
                Issue.record("expected setup to pause")
            } catch is CancellationError {}
        }
        let nodeBefore = await lima.guest(["docker", "inspect", "-f", "{{.Id}}", "kind-control-plane"], timeout: 20)
        try await setup.provision(manifest, identity: identity, stage: stage, detail: detail)
        #expect(updates.values.contains(where: { $0.contains("workloads ready") }))
        if ProcessInfo.processInfo.environment["ATE_MAC_RESET_VALIDATION"] == "1" {
            #expect(updates.values.contains(where: { $0.contains("received") }))
            #expect(updates.values.contains("creating the Kubernetes cluster"))
            #expect(updates.values.contains("waiting for SSH"))
        }
        let nodeAfter = await lima.guest(["docker", "inspect", "-f", "{{.Id}}", "kind-control-plane"], timeout: 20)
        #expect(nodeBefore.output == nodeAfter.output)
        #expect(fm.fileExists(atPath: paths.kubeconfig.path))
        if ProcessInfo.processInfo.environment["ATE_MAC_RESET_VALIDATION"] == "1",
           let previousKubeconfig {
            #expect(try Data(contentsOf: paths.kubeconfig) != previousKubeconfig)
        }
        let socket = paths.limaHome.appendingPathComponent("substrate/sock/docker.sock")
        let dockerAPI = await Command.run(URL(fileURLWithPath: "/usr/bin/curl"),
                                          ["-fsS", "--unix-socket", socket.path, "http://localhost/version"])
        #expect(dockerAPI.status == 0)
        #expect(try String(contentsOf: paths.installedImage, encoding: .utf8) == identity)
        #expect(await lima.run(["stop", Lima.instance]).status == 0)
        #expect(await lima.run(["start", "--tty=false", Lima.instance]).status == 0)
        try await setup.provision(manifest, identity: identity, stage: stage)
        let script = try Data(contentsOf: paths.statsScript)
        var ready = false
        for _ in 0..<30 {
            let result = await lima.guest(["python3", "-"], input: script, timeout: 20)
            if let last = result.output.split(separator: "\n").last,
               let stats = try? GuestStats.decode(Data(last.utf8)), stats.ready {
                ready = true
                break
            }
            try await Task.sleep(for: .seconds(2))
        }
        #expect(ready)
        #expect(await AteAPI(paths: paths).actors() != nil)
        try "earlier-release".write(to: paths.installedImage, atomically: true, encoding: .utf8)
        try await setup.provision(manifest, identity: identity, stage: stage)
        #expect(try String(contentsOf: paths.installedImage, encoding: .utf8) == "earlier-release")
        try identity.write(to: paths.installedImage, atomically: true, encoding: .utf8)
        // Legacy installs have an image-id but no setup-identity. Provision
        // must leave their kubeconfig and cluster untouched.
        let kubeconfig = try Data(contentsOf: paths.kubeconfig)
        try fm.removeItem(at: paths.setupIdentity)
        try await setup.provision(manifest, identity: identity, stage: stage)
        #expect(try Data(contentsOf: paths.kubeconfig) == kubeconfig)
        try identity.write(to: paths.setupIdentity, atomically: true, encoding: .utf8)
        #expect(await lima.run(["stop", Lima.instance]).status == 0)
    }
}
