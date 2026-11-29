import CryptoKit
import Foundation

/// Where the disk image is published. The app downloads it the first time it
/// creates the VM, so the DMG doesn't carry it. A GitHub release asset can't
/// exceed 2 GiB, so the image is published as fixed-size parts.
struct ImageSource: Equatable {
    let baseURL: String
    let parts: Int
    let partSize: Int64
    let size: Int64
    let sha256: String

    /// Reads IMAGE_URL, IMAGE_PARTS, IMAGE_PART_SIZE, IMAGE_SIZE and
    /// IMAGE_SHA256 from image.env. Nil if the image is bundled instead.
    init?(env: [String: String]) {
        guard let base = env["IMAGE_URL"],
              let parts = env["IMAGE_PARTS"].flatMap({ Int($0) }), parts > 0,
              let partSize = env["IMAGE_PART_SIZE"].flatMap({ Int64($0) }), partSize > 0,
              let size = env["IMAGE_SIZE"].flatMap({ Int64($0) }),
              size > partSize * Int64(parts - 1), size <= partSize * Int64(parts),
              let sha = env["IMAGE_SHA256"] else { return nil }
        baseURL = base
        self.parts = parts
        self.partSize = partSize
        self.size = size
        sha256 = sha.lowercased()
    }

    func partName(_ i: Int) -> String { String(format: "substrate.qcow2.%02d", i) }

    func partURL(_ i: Int) -> String { "\(baseURL)/\(partName(i))" }

    func partLength(_ i: Int) -> Int64 { i < parts - 1 ? partSize : size - partSize * Int64(parts - 1) }
}

enum ImageDownload {
    /// Downloads the parts into directory, then joins them into dest after
    /// checking the SHA-256 of the whole. Parts already complete are kept and a
    /// partial one resumes, so an interrupted download carries on where it
    /// stopped. Each part's bytes are deleted once joined. progress reports the
    /// bytes downloaded so far.
    static func fetch(_ src: ImageSource, directory: URL, to dest: URL, log: URL,
                      progress: @escaping @Sendable (Int64) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = { (i: Int) in directory.appendingPathComponent(src.partName(i)) }

        let poll = Task.detached {
            while !Task.isCancelled {
                progress((0..<src.parts).reduce(0) { $0 + min(fileSize(file($1)), src.partLength($1)) })
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        defer { poll.cancel() }

        for i in 0..<src.parts {
            let want = src.partLength(i)
            if fileSize(file(i)) > want { try? fm.removeItem(at: file(i)) }
            if fileSize(file(i)) == want { continue }
            // -C - resumes a partial file; --fail turns an HTTP error into a
            // failure instead of saving the error page.
            let r = await Command.run(
                URL(fileURLWithPath: "/usr/bin/curl"),
                ["--location", "--fail", "--silent", "--show-error", "--continue-at", "-",
                 "--connect-timeout", "30", "--retry", "3", "--retry-delay", "2",
                 "--output", file(i).path, src.partURL(i)],
                log: log)
            guard r.status == 0, fileSize(file(i)) == want else {
                throw Failure("downloading \(src.partName(i)) failed, see Show Log; check the network and Start again")
            }
        }
        progress(src.size)

        try await Task.detached { try join(src, file, to: dest) }.value
    }

    private static func join(_ src: ImageSource, _ file: (Int) -> URL, to dest: URL) throws {
        let fm = FileManager.default
        let tmp = dest.appendingPathExtension("partial")
        try? fm.removeItem(at: tmp)
        guard fm.createFile(atPath: tmp.path, contents: nil) else {
            throw Failure("cannot create \(tmp.path)")
        }
        let out = try FileHandle(forWritingTo: tmp)
        defer { try? out.close() }
        var hasher = SHA256()
        for i in 0..<src.parts {
            let input = try FileHandle(forReadingFrom: file(i))
            while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
                try out.write(contentsOf: chunk)
            }
            try input.close()
            try fm.removeItem(at: file(i))
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == src.sha256 else {
            try? fm.removeItem(at: tmp)
            throw Failure("the downloaded image has the wrong checksum; Start again to download it afresh")
        }
        try? fm.removeItem(at: dest)
        try fm.moveItem(at: tmp, to: dest)
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let n = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber
        return n?.int64Value ?? 0
    }
}
