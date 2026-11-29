import AppKit
import Foundation

enum Phase: Equatable {
    case unknown, notCreated, stopped, starting, running, stopping, failed
}

enum Prefs {
    static let cpus = "cpus"
    static let memoryGiB = "memoryGiB"
    static let diskGiB = "diskGiB"

    static func register() {
        UserDefaults.standard.register(defaults: [cpus: 4, memoryGiB: 6, diskGiB: 40])
    }
}

@MainActor
final class Controller: ObservableObject {
    @Published var phase: Phase = .unknown
    /// The guest status summary while running, or an error.
    @Published var detail = ""
    @Published var ready = false
    /// What the app is doing before the VM boots, such as downloading the
    /// disk image. Shown in place of the status while starting.
    @Published var progress: String?
    /// The bundled image differs from the one the instance was created from.
    @Published var newImage = false
    /// The latest stats from the guest, while it is running.
    @Published var stats: GuestStats?
    /// Recent VM CPU and memory use, oldest first, for the charts.
    @Published var history: [Sample] = []
    /// Actors and actor templates, fetched only while the window is open.
    @Published var actors: [AteAPI.Actor]?
    @Published var templates: [AteAPI.Template]?
    /// The status window is open, so poll more often and fetch the extra detail.
    var windowVisible = false {
        didSet { if windowVisible && !oldValue { Task { if !busy { await poll() } } } }
    }

    struct Sample: Identifiable {
        let time: Date
        let cpuPercent: Double
        let memoryFraction: Double
        var id: Date { time }
    }

    static let historyLength = 60

    let paths = Paths()
    /// The bundled image.env: API_PORT, SUBSTRATE_REV, IMAGE_ID, and where to
    /// download the disk image from.
    private(set) var imageInfo: [String: String] = [:]
    private lazy var lima = Lima(paths: paths)
    private lazy var ateAPI = AteAPI(paths: paths)
    private var busy = false

    private let statusTimeout: TimeInterval = 20
    private var watchdog = Watchdog()

    // What the log last recorded, so it records changes rather than every poll.
    private var loggedStatus = ""
    private var loggedPods: [String: GuestStats.Pod.Health]?
    private var loggedNewImage = false
    private var unresponsiveSince: Date?

    init() {
        Prefs.register()
        try? FileManager.default.createDirectory(at: paths.state, withIntermediateDirectories: true)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        imageInfo = (try? readImageEnv()) ?? [:]
        let image = imageInfo["IMAGE_ID"] ?? "?"
        log("app: started, version \(version), image \(image), state in \(paths.state.path)")

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.log("app: Mac is going to sleep") }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.log("app: Mac woke from sleep; checking the guest")
                if !self.busy { await self.poll() }
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.log("app: quitting") }
        }
        Task { await pollLoop() }
    }

    var shellSetup: String {
        "export KUBECONFIG=\"\(paths.kubeconfig.path)\"\nexport PATH=\"\(paths.binDir.path):$PATH\"\n"
    }

    func start() {
        watchdog.reset()
        perform("start", .starting) { [self] in
            if await lima.status() == nil {
                log("start: no instance yet, creating one")
                try await create()
            } else {
                let d = UserDefaults.standard
                let cpus = d.integer(forKey: Prefs.cpus), memory = d.integer(forKey: Prefs.memoryGiB)
                log("start: applying settings: \(cpus) CPUs, \(memory) GiB memory")
                try await check(lima.run(["edit", "--tty=false", Lima.instance,
                                          "--cpus", String(cpus), "--memory", String(memory)]),
                                "apply settings")
            }
            log("start: booting the VM")
            try await check(lima.run(["start", "--tty=false", Lima.instance]), "start")
            removeDownloadedImage()
        }
    }

    func stop(then: (() -> Void)? = nil) {
        perform("stop", .stopping) { [self] in
            try await check(lima.run(["stop", Lima.instance]), "stop")
            then?()
        }
    }

    func restart() {
        watchdog.reset()
        perform("restart", .starting) { [self] in
            try await forceRestart()
        }
    }

    func reset() {
        watchdog.reset()
        perform("reset", .starting) { [self] in
            if await lima.status() != nil {
                log("reset: deleting the instance")
                try await check(lima.run(["delete", "--force", Lima.instance]), "delete")
            }
            try await create()
            log("reset: booting the VM")
            try await check(lima.run(["start", "--tty=false", Lima.instance]), "start")
            removeDownloadedImage()
        }
    }

    /// Stops the VM, forcing it if the guest doesn't shut down, then starts it.
    private func forceRestart() async throws {
        log("restart: stopping the VM")
        if await lima.run(["stop", Lima.instance], timeout: 90).status != 0 {
            log("restart: the VM didn't stop cleanly; forcing it")
            try await check(lima.run(["stop", "--force", Lima.instance]), "force stop")
        }
        log("restart: booting the VM")
        try await check(lima.run(["start", "--tty=false", Lima.instance]), "start")
    }

    private func create() async throws {
        let d = UserDefaults.standard
        let env = try readImageEnv()
        guard let port = env["API_PORT"] else { throw Failure("image.env has no API_PORT") }
        let image = try await ensureImage(env)
        var t = try String(contentsOf: paths.template, encoding: .utf8)
        for (k, v) in [
            "@IMAGE@": image.path,
            "@CPUS@": String(d.integer(forKey: Prefs.cpus)),
            "@MEMORY@": "\(d.integer(forKey: Prefs.memoryGiB))GiB",
            "@DISK@": "\(d.integer(forKey: Prefs.diskGiB))GiB",
            "@APIPORT@": port,
        ] {
            t = t.replacingOccurrences(of: k, with: v)
        }
        try t.write(to: paths.renderedTemplate, atomically: true, encoding: .utf8)
        log("create: wrote \(paths.renderedTemplate.path): \(d.integer(forKey: Prefs.cpus)) CPUs, "
            + "\(d.integer(forKey: Prefs.memoryGiB)) GiB memory, \(d.integer(forKey: Prefs.diskGiB)) GiB disk, "
            + "API port \(port), image \(env["IMAGE_ID"] ?? "?")")
        log("create: creating the instance from \(image.path)")
        try await check(lima.run(["create", "--tty=false", "--name", Lima.instance, paths.renderedTemplate.path]),
                        "create")

        let fm = FileManager.default
        try? fm.removeItem(at: paths.kubeconfig)
        try fm.copyItem(at: paths.bundledKubeconfig, to: paths.kubeconfig)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.kubeconfig.path)
        try (env["IMAGE_ID"] ?? "").write(to: paths.installedImage, atomically: true, encoding: .utf8)
        log("create: installed the kubeconfig at \(paths.kubeconfig.path)")
    }

    /// The disk image to create the VM from: the one bundled in the app, or
    /// else the one downloaded from IMAGE_URL, which is fetched if it isn't
    /// already in the state directory.
    private func ensureImage(_ env: [String: String]) async throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.image.path) { return paths.image }
        guard let source = ImageSource(env: env) else {
            throw Failure("the app has neither a bundled image nor a download URL for one")
        }
        if let size = (try? fm.attributesOfItem(atPath: paths.downloadedImage.path)[.size]) as? NSNumber,
           size.int64Value == source.size {
            log("image: using the earlier download at \(paths.downloadedImage.path)")
            return paths.downloadedImage
        }
        log("image: downloading \(source.parts) parts from \(source.baseURL)")
        let began = Date()
        defer { progress = nil }
        try await ImageDownload.fetch(source, directory: paths.imageDownloads, to: paths.downloadedImage,
                                      log: paths.log) { [weak self] bytes in
            let text = "Downloading the image: \(Int(Double(bytes) / Double(source.size) * 100))% of "
                + ByteCountFormatter.string(fromByteCount: source.size, countStyle: .file)
            Task { @MainActor in self?.progress = text }
        }
        log("image: downloaded in \(Log.duration(since: began))")
        return paths.downloadedImage
    }

    /// Lima has copied the image into the instance by now, so the download
    /// only takes up disk. Reset downloads it again.
    private func removeDownloadedImage() {
        try? FileManager.default.removeItem(at: paths.downloadedImage)
    }

    private func perform(_ name: String, _ phase: Phase, _ body: @escaping () async throws -> Void) {
        guard !busy else {
            log("\(name): skipped, another action is running")
            return
        }
        busy = true
        self.phase = phase
        ready = false
        detail = ""
        let began = Date()
        log("\(name): started")
        Task {
            do {
                try await body()
                log("\(name): finished in \(Log.duration(since: began))")
            } catch {
                self.phase = .failed
                detail = "\(error)"
                log("\(name): failed after \(Log.duration(since: began)): \(error)")
            }
            busy = false
            await poll()
        }
    }

    private func pollLoop() async {
        while true {
            if !busy { await poll() }
            try? await Task.sleep(for: .seconds(windowVisible ? 2 : 5))
        }
    }

    private func poll() async {
        await pollOnce()
        logChanges()
    }

    private func pollOnce() async {
        let s = await lima.status()
        guard !busy else { return }
        switch s {
        case nil:
            if phase != .failed { phase = .notCreated }
            newImage = false
            stats = nil
            clearDetail()
            return
        case "Running":
            if watchdog.gaveUp { return }
            phase = .running
            let script = try? Data(contentsOf: paths.statsScript)
            let r = await lima.guest(["python3", "-"], input: script, timeout: statusTimeout)
            guard !busy else { return }
            // ate-mac-stats.py exits 0 or 1. Anything else means it never
            // ran: ssh failed or timed out.
            if r.status == 0 || r.status == 1 {
                if let since = unresponsiveSince {
                    log("guest: responding again after \(Log.duration(since: since))")
                    unresponsiveSince = nil
                }
                watchdog.responsive()
                if let s = try? GuestStats.decode(Data(lastLine(r.output).utf8)) {
                    stats = s
                    ready = s.ready
                    detail = s.summary
                    record(s.vm)
                    if windowVisible && s.ready {
                        await fetchSubstrateObjects()
                    }
                } else {
                    let unreadable = "unreadable status, see Show Log"
                    if detail != unreadable {
                        log("guest: ate-mac-stats.py printed something other than its JSON\n\(Log.indent(r.output))")
                    }
                    stats = nil
                    ready = false
                    detail = unreadable
                }
            } else {
                if unresponsiveSince == nil {
                    unresponsiveSince = Date()
                    let why = r.status == CommandResult.timedOut ? "timed out" : "exit \(r.status)"
                    log("guest: not responding (\(why))\n\(Log.indent(r.output))")
                }
                ready = false
                stats = nil
                handle(watchdog.unresponsive(at: Date()))
            }
        default:
            if phase != .failed { phase = .stopped }
            ready = false
            stats = nil
            clearDetail()
        }
        let installed = (try? String(contentsOf: paths.installedImage, encoding: .utf8)) ?? ""
        newImage = installed != ((try? readImageEnv())?["IMAGE_ID"] ?? "")
    }

    /// Forgets what only makes sense while the VM runs.
    private func clearDetail() {
        history = []
        actors = nil
        templates = nil
    }

    private func record(_ vm: GuestStats.VM) {
        history.append(Sample(
            time: Date(), cpuPercent: vm.cpuPercent,
            memoryFraction: Double(vm.memoryUsedBytes) / Double(max(vm.memoryTotalBytes, 1))))
        if history.count > Controller.historyLength {
            history.removeFirst(history.count - Controller.historyLength)
        }
    }

    /// Fetches actors and templates. A failed call leaves the last result in
    /// place, so a slow ate-api-server doesn't blank the list.
    private func fetchSubstrateObjects() async {
        async let actors = ateAPI.actors()
        async let templates = ateAPI.templates()
        let (a, t) = await (actors, templates)
        if let a { self.actors = a }
        if let t { self.templates = t }
    }

    /// The last lines a container logged, or an error message.
    func logs(namespace: String, pod: String, container: String, previous: Bool = false) async -> String {
        var args = ["ate-ctr", "exec", "kind-control-plane", "kubectl", "--kubeconfig=/etc/kubernetes/admin.conf",
                    "logs", "-n", namespace, pod, "-c", container, "--tail=300"]
        if previous { args.append("--previous") }
        let r = await lima.guest(args, timeout: 20)
        if r.status == CommandResult.timedOut { return "Timed out fetching logs." }
        return r.output.isEmpty ? "(no output)" : r.output
    }

    /// Logs the overall status, each pod's health, and the new-image hint when
    /// they change.
    private func logChanges() {
        let status = "\(phase)" + (detail.isEmpty ? "" : ": \(detail)")
        if status != loggedStatus {
            log("status: \(status)")
            loggedStatus = status
        }
        if newImage != loggedNewImage {
            log(newImage ? "app: the bundled image differs from the instance's; Reset to use it"
                         : "app: the instance uses the bundled image")
            loggedNewImage = newImage
        }

        guard let stats else {
            loggedPods = nil
            return
        }
        let now = Dictionary(uniqueKeysWithValues: stats.pods.map { ($0.id, $0.health) })
        defer { loggedPods = now }
        guard let before = loggedPods else {
            let healthy = now.values.filter { $0 == .healthy }.count
            log("pods: \(now.count) total, \(healthy) healthy")
            return
        }
        for pod in stats.pods {
            let why = pod.detail.isEmpty ? "" : " (\(pod.detail))"
            if let old = before[pod.id] {
                if old != pod.health { log("pod \(pod.id): \(old.rawValue) -> \(pod.health.rawValue)\(why)") }
            } else {
                log("pod \(pod.id): appeared, \(pod.health.rawValue)\(why)")
            }
        }
        for id in before.keys where now[id] == nil {
            log("pod \(id): gone")
        }
    }

    private func log(_ text: String) {
        Log.append(paths.log, text)
    }

    private func handle(_ action: Watchdog.Action) {
        switch action {
        case .none:
            detail = watchdog.armed ? "guest not responding" : "waiting for the guest"
        case .giveUp:
            log("watchdog: guest hung again after a restart; giving up")
            phase = .failed
            detail = "guest keeps hanging; try Restart or Reset"
        case .restart:
            log("watchdog: guest not responding for \(Int(watchdog.unresponsiveLimit))s; restarting")
            perform("watchdog restart", .starting) { [self] in
                do {
                    try await forceRestart()
                } catch {
                    log("watchdog: restart failed; giving up")
                    watchdog.restartFailed()
                    throw error
                }
            }
        }
    }

    /// stderr is mixed into the output, so skip anything before the JSON line.
    private func lastLine(_ output: String) -> String {
        output.split(separator: "\n").last.map(String.init) ?? ""
    }

    private func readImageEnv() throws -> [String: String] {
        var env: [String: String] = [:]
        for line in try String(contentsOf: paths.imageEnv, encoding: .utf8).split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { env[kv[0]] = kv[1] }
        }
        return env
    }

    private func check(_ r: CommandResult, _ what: String) throws {
        if r.status != 0 {
            throw Failure("\(what) failed, see Show Log")
        }
    }
}

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}
