import CryptoKit
import Foundation

struct DependencyManifest: Decodable {
    struct Artifact: Decodable {
        let url: URL
        let sha256: String
    }
    let schema: Int
    let substrateVersion: String
    let substrateCommit: String
    let lima: Artifact
    let ubuntu: Artifact
    let docker: Artifact
    let kind: Artifact
    let kubectl: Artifact
    let kubectlAte: Artifact
    let bootstrap: Artifact
    let nodeImage: String
    let registryImage: String
    let imageRepo: String

    static func load(_ url: URL) throws -> (DependencyManifest, String) {
        let data = try Data(contentsOf: url)
        let manifest = try JSONDecoder().decode(Self.self, from: data)
        guard manifest.schema == 1 else { throw Failure("unsupported dependency manifest") }
        for artifact in [manifest.lima, manifest.ubuntu, manifest.docker, manifest.kind,
                         manifest.kubectl, manifest.kubectlAte, manifest.bootstrap] {
            guard artifact.url.scheme == "https",
                  artifact.sha256.count == 64,
                  artifact.sha256.allSatisfy({ "0123456789abcdef".contains($0) }) else {
                throw Failure("invalid dependency URL or checksum")
            }
        }
        return (manifest, SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    var guestEnvironment: String {
        let values = [
            "DOCKER_URL": docker.url.absoluteString, "DOCKER_SHA": docker.sha256,
            "KIND_URL": kind.url.absoluteString, "KIND_SHA": kind.sha256,
            "KUBECTL_URL": kubectl.url.absoluteString, "KUBECTL_SHA": kubectl.sha256,
            "NODE_IMAGE": nodeImage, "REGISTRY_IMAGE": registryImage,
            "SUBSTRATE_VERSION": substrateVersion, "IMAGE_REPO": imageRepo,
        ]
        return values.keys.sorted().map { "\($0)=\(Self.quote(values[$0]!))" }.joined(separator: "\n") + "\n"
    }

    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum VerifiedDownload {
    static func digest(_ file: URL) throws -> String {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var hasher = SHA256()
        while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fetch(_ artifact: DependencyManifest.Artifact, cache: URL, log: URL,
                      status: StatusUpdate? = nil) async throws -> URL {
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let dest = cache.appendingPathComponent(artifact.sha256)
        status?("checking the download cache")
        if (try? digest(dest)) == artifact.sha256 {
            status?("using the verified cached download")
            return dest
        }
        let partial = dest.appendingPathExtension("partial")
        if (try? digest(partial)) == artifact.sha256 {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: partial, to: dest)
            status?("using the verified completed download")
            return dest
        }
        status?("downloading from the pinned release")
        let monitor = Task {
            var previous: Int64 = -1
            while !Task.isCancelled {
                let size = (try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?
                    .int64Value ?? 0
                if size != previous {
                    status?("received \(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))")
                    previous = size
                }
                do { try await Task.sleep(for: .milliseconds(250)) }
                catch { break }
            }
        }
        var result = await Command.run(URL(fileURLWithPath: "/usr/bin/curl"),
                                       ["-fLsS", "--connect-timeout", "30", "--retry", "3",
                                        "--speed-limit", "1024", "--speed-time", "60",
                                        "-C", "-", "-o", partial.path, artifact.url.absoluteString], log: log)
        // Some upstream endpoints don't support Range requests.
        if result.status == 33 || result.status == 36 || result.status == 22 {
            status?("retrying without download resume")
            try? FileManager.default.removeItem(at: partial)
            result = await Command.run(URL(fileURLWithPath: "/usr/bin/curl"),
                                       ["-fLsS", "--connect-timeout", "30", "--retry", "3",
                                        "--speed-limit", "1024", "--speed-time", "60",
                                        "-o", partial.path, artifact.url.absoluteString], log: log)
        }
        monitor.cancel()
        await monitor.value
        guard result.status == 0 else {
            throw Failure("download failed: \(artifact.url.lastPathComponent); check the network and retry")
        }
        status?("verifying the SHA-256 checksum")
        guard try digest(partial) == artifact.sha256 else {
            try? FileManager.default.removeItem(at: partial)
            throw Failure("checksum mismatch: \(artifact.url.lastPathComponent)")
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: partial, to: dest)
        status?("download verified")
        return dest
    }
}
