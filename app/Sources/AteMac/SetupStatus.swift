import Foundation

typealias StatusUpdate = @Sendable (String) -> Void

struct SetupStatus: Equatable {
    let stage: String
    var detail: String?

    var message: String {
        guard let detail, !detail.isEmpty else { return stage }
        return "\(stage): \(detail)"
    }
}

/// Frame bytes before decoding so split UTF-8 characters and terminal-style
/// carriage returns do not produce broken or delayed progress messages.
struct OutputLines {
    private var pending = Data()
    private var dropping = false
    static let limit = 16 * 1024

    mutating func append(_ data: Data) -> [String] {
        var lines: [String] = []
        for byte in data {
            if byte == 10 || byte == 13 {
                if !dropping && !pending.isEmpty {
                    lines.append(String(decoding: pending, as: UTF8.self))
                }
                pending.removeAll(keepingCapacity: true)
                dropping = false
            } else if !dropping {
                if pending.count < Self.limit {
                    pending.append(byte)
                } else {
                    pending.removeAll(keepingCapacity: true)
                    dropping = true
                }
            }
        }
        return lines
    }

    mutating func finish() -> String? {
        defer { pending.removeAll(); dropping = false }
        return !dropping && !pending.isEmpty ? String(decoding: pending, as: UTF8.self) : nil
    }
}

enum SetupMessage {
    private static let dockerLayer = try! NSRegularExpression(pattern:
        #"^([a-f0-9]{12}): (Pulling fs layer|Downloading|Download complete|Extracting|Pull complete|Already exists|Waiting|Verifying Checksum)(?:\s+((?:\[[=> ]*\]\s*)?[0-9]+(?:\.[0-9]+)?(?:[kKMGTPE]i?)?B(?:/[0-9]+(?:\.[0-9]+)?(?:[kKMGTPE]i?)?B)?))?$"#)
    private static let rollout = try! NSRegularExpression(pattern:
        #"^Waiting for (deployment|daemon set|statefulset) "([a-z0-9.-]+)" rollout to finish: ((?:[0-9]+ out of [0-9]+ new (?:replicas|pods) have been updated|[0-9]+ old replicas are pending termination|[0-9]+ of [0-9]+ updated (?:replicas|pods) are available)\.\.\.)$"#)

    static func output(_ update: @escaping StatusUpdate) -> StatusUpdate {
        { line in
            if let detail = parse(line) { update(detail) }
        }
    }

    static func parse(_ raw: String) -> String? {
        let line = raw.replacingOccurrences(of: "\u{1b}\\[[0-?]*[ -/]*[@-~]",
                                            with: "", options: .regularExpression)
        if line.hasPrefix("ATE_STATUS\t") {
            let detail = String(line.dropFirst("ATE_STATUS\t".count))
            return valid(detail) ? detail : nil
        }
        // Lima logs are adapted to fixed messages, never displayed verbatim.
        var limaMessage: String?
        if let data = line.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            limaMessage = json["msg"] as? String
        } else if let range = line.range(of: "msg=\"") {
            limaMessage = String(line[range.upperBound...])
        }
        if let message = limaMessage {
            for (needle, detail) in [
                ("Attempting to download the image", "downloading the Ubuntu cloud image"),
                ("Using cache", "using the cached Ubuntu image"),
                ("Resize instance", "preparing the VM disk"),
                ("Starting VZ", "starting virtualization"),
                ("SSH connection (essential)", "waiting for SSH"),
                ("User session to be ready", "initializing the SSH session"),
                ("Persistent SSH ControlMaster", "establishing the SSH connection"),
                ("Guest agent to be running", "waiting for the guest agent"),
                ("Boot scripts to be finished", "waiting for guest initialization"),
                ("READY. Run", "guest initialization complete"),
            ] where message.contains(needle) { return detail }
        }
        // Docker layer IDs and numeric transfer sizes are safe to show.
        if let match = dockerLayer.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
           let idRange = Range(match.range(at: 1), in: line),
           let actionRange = Range(match.range(at: 2), in: line) {
            var detail = "\(line[actionRange].lowercased()) layer \(line[idRange])"
            if let sizeRange = Range(match.range(at: 3), in: line) {
                detail += ": \(line[sizeRange].trimmingCharacters(in: .whitespaces))"
            }
            return valid(detail) ? detail : nil
        }
        for (needle, detail) in [
            ("Ensuring node image", "checking the Kubernetes node image"),
            ("Preparing nodes", "preparing the Kubernetes node"),
            ("Writing configuration", "writing Kubernetes configuration"),
            ("Starting control-plane", "starting the Kubernetes control plane"),
            ("Installing CNI", "installing Kubernetes networking"),
            ("Installing StorageClass", "installing local storage"),
            ("Waiting", "waiting for the Kubernetes control plane"),
        ] where (line.hasPrefix(" • ") || line.hasPrefix(" ✓ ")) && line.contains(needle) {
            return detail
        }
        if line.hasPrefix("[step]: ") {
            let step = String(line.dropFirst("[step]: ".count))
            if step == "Waiting for ATE system components to be ready..." {
                return "waiting for Substrate services to be ready"
            }
            if step.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil {
                return step.replacingOccurrences(of: "_", with: " ")
            }
        }
        if let match = rollout.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
           let name = Range(match.range(at: 2), in: line),
           let progress = Range(match.range(at: 3), in: line) {
            let detail = "waiting for \(line[name]): \(line[progress])"
            return valid(detail) ? detail : nil
        }
        return nil
    }

    static func valid(_ detail: String) -> Bool {
        !detail.isEmpty && detail.count <= 240
            && !detail.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

private final class StatusSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// Coalesce updates, and reject callbacks from old stages or paused actions.
@MainActor
final class SetupStatusTracker {
    private(set) var status: SetupStatus?
    private var generation = UUID()
    private var sequence = StatusSequence()
    private var lastSequence = 0
    private var accepting = true
    private var pending: String?
    private var flush: Task<Void, Never>?
    private var lastEmission: ContinuousClock.Instant?
    private let interval: Duration
    private let changed: @MainActor (SetupStatus?) -> Void

    init(interval: Duration = .milliseconds(250),
         changed: @escaping @MainActor (SetupStatus?) -> Void) {
        self.interval = interval
        self.changed = changed
    }

    func begin(_ stage: String) {
        flush?.cancel()
        flush = nil
        pending = nil
        lastEmission = nil
        generation = UUID()
        sequence = StatusSequence()
        lastSequence = 0
        accepting = true
        status = SetupStatus(stage: stage)
        changed(status)
    }

    func receiver() -> StatusUpdate {
        let token = generation
        let counter = sequence
        return { [weak self] detail in
            let number = counter.next()
            Task { @MainActor [weak self] in
                self?.receive(detail, generation: token, number: number)
            }
        }
    }

    func pause() {
        begin("Cancelling after the current setup stage")
        accepting = false
    }

    func finish() {
        flush?.cancel()
        flush = nil
        pending = nil
        generation = UUID()
        accepting = false
        status = nil
        changed(nil)
    }

    private func receive(_ detail: String, generation token: UUID, number: Int) {
        guard accepting, token == generation, status != nil,
              number > lastSequence, SetupMessage.valid(detail) else { return }
        lastSequence = number
        pending = detail
        if status?.detail == detail {
            flush?.cancel()
            flush = nil
            pending = nil
            return
        }
        let elapsed = lastEmission?.duration(to: .now) ?? interval
        if elapsed >= interval {
            emit()
        } else if flush == nil {
            let delay = interval - elapsed
            flush = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: delay) }
                catch { return }
                guard let self, self.generation == token else { return }
                self.emit()
            }
        }
    }

    private func emit() {
        guard let pending else { return }
        flush?.cancel()
        status?.detail = pending
        self.pending = nil
        flush = nil
        lastEmission = .now
        changed(status)
    }
}
