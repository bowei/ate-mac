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
    /// The current first-run stage and live substatus, shown while starting.
    @Published var progress: SetupStatus?
    @Published private(set) var setupChecklist = SetupChecklist()
    /// The pinned dependencies differ from the existing installation.
    @Published var newImage = false
    /// The latest stats from the guest, while it is running.
    @Published var stats: GuestStats?
    @Published private(set) var eventReadState = EventReadState()
    @Published private(set) var deletingResource: DeletableResource?
    @Published private(set) var actorActionInProgress = false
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
    /// Setup identity and version, retained for the existing overview display.
    private(set) var imageInfo: [String: String] = [:]
    private lazy var lima = Lima(paths: paths)
    private lazy var ateAPI = AteAPI(paths: paths)
    private var busy = false
    private var cancelRequested = false
    private lazy var setupStatus = SetupStatusTracker { [weak self] status in
        self?.progress = status
        self?.setupChecklist.update(status)
    }

    private func setupDetail() -> StatusUpdate { setupStatus.receiver() }
    private func setupOutput() -> StatusUpdate { SetupMessage.output(setupDetail()) }
    private func setupComplete(_ step: SetupStep) { setupChecklist.complete(step) }

    private var startSteps: [SetupStep] {
        guard FileManager.default.fileExists(atPath: paths.installedImage.path) else {
            return SetupStep.allCases
        }
        return FileManager.default.fileExists(atPath: paths.setupIdentity.path)
            ? [.lima, .client, .boot, .readiness] : [.lima, .client, .boot]
    }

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
        do {
            eventReadState = try EventReadState.load(paths.state.appendingPathComponent("read-events.json"))
        } catch {
            log("app: could not load read events: \(error)")
        }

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

    var unreadEventCount: Int {
        eventReadState.unreadCount(stats?.events ?? [])
    }

    func markEventRead(_ event: GuestStats.Event) {
        guard !eventReadState.isRead(event) else { return }
        eventReadState.markRead(event)
        saveReadEvents()
    }

    func markAllEventsRead() {
        eventReadState.markAllRead(stats?.events ?? [])
        saveReadEvents()
    }

    private func saveReadEvents() {
        do {
            try eventReadState.save(paths.state.appendingPathComponent("read-events.json"))
        } catch {
            log("app: could not save read events: \(error)")
        }
    }

    func start() {
        watchdog.reset()
        perform("start", .starting, steps: startSteps) { [self] in
            let (manifest, identity) = try DependencyManifest.load(paths.dependencies)
            let setup = FirstRun(paths: paths)
            try await setup.prepareTools(manifest, stage: setupStage, detail: setupDetail, complete: setupComplete)
            if await lima.status() == nil {
                log("start: no instance yet, creating one")
                try setupStage(SetupStep.vm.rawValue)
                let d = UserDefaults.standard
                try await setup.create(manifest, cpus: d.integer(forKey: Prefs.cpus),
                                       memory: d.integer(forKey: Prefs.memoryGiB),
                                       disk: d.integer(forKey: Prefs.diskGiB), onOutput: setupOutput())
            } else {
                let d = UserDefaults.standard
                let cpus = d.integer(forKey: Prefs.cpus), memory = d.integer(forKey: Prefs.memoryGiB)
                log("start: applying settings: \(cpus) CPUs, \(memory) GiB memory")
                try await check(lima.run(["edit", "--tty=false", Lima.instance,
                                          "--cpus", String(cpus), "--memory", String(memory)]),
                                "apply settings")
            }
            setupComplete(.vm)
            log("start: booting the VM")
            try setupStage(SetupStep.boot.rawValue)
            try await check(lima.run(["start", "--tty=false", Lima.instance], onOutput: setupOutput()), "start")
            setupComplete(.boot)
            try await setup.provision(manifest, identity: identity, stage: setupStage, detail: setupDetail,
                                      complete: setupComplete)
            imageInfo = try readImageEnv()
        }
    }

    func stop(then: (() -> Void)? = nil) {
        perform("stop", .stopping) { [self] in
            try await check(lima.run(["stop", Lima.instance]), "stop")
            then?()
        }
    }

    func restart() {
        if FileManager.default.fileExists(atPath: paths.setupIdentity.path),
           !FileManager.default.fileExists(atPath: paths.installedImage.path) {
            start()
            return
        }
        watchdog.reset()
        perform("restart", .starting, steps: [.lima, .client, .boot]) { [self] in
            let manifest = try DependencyManifest.load(paths.dependencies).0
            try await FirstRun(paths: paths).prepareTools(manifest, stage: setupStage, detail: setupDetail,
                                                         complete: setupComplete)
            try await forceRestart()
        }
    }

    func reset() {
        watchdog.reset()
        perform("reset", .starting, steps: SetupStep.allCases) { [self] in
            let (manifest, identity) = try DependencyManifest.load(paths.dependencies)
            let setup = FirstRun(paths: paths)
            try await setup.prepareTools(manifest, stage: setupStage, detail: setupDetail, complete: setupComplete)
            try setupStage(SetupStep.vm.rawValue)
            if await lima.status() != nil {
                log("reset: deleting the instance")
                try await check(lima.run(["delete", "--force", Lima.instance]), "delete")
            }
            try? FileManager.default.removeItem(at: paths.installedImage)
            try? FileManager.default.removeItem(at: paths.setupIdentity)
            let d = UserDefaults.standard
            try await setup.create(manifest, cpus: d.integer(forKey: Prefs.cpus),
                                   memory: d.integer(forKey: Prefs.memoryGiB),
                                   disk: d.integer(forKey: Prefs.diskGiB), onOutput: setupOutput())
            setupComplete(.vm)
            log("reset: booting the VM")
            try setupStage(SetupStep.boot.rawValue)
            try await check(lima.run(["start", "--tty=false", Lima.instance], onOutput: setupOutput()), "start")
            setupComplete(.boot)
            try await setup.provision(manifest, identity: identity, stage: setupStage, detail: setupDetail,
                                      complete: setupComplete)
            imageInfo = try readImageEnv()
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
        try setupStage(SetupStep.boot.rawValue)
        try await check(lima.run(["start", "--tty=false", Lima.instance], onOutput: setupOutput()), "start")
        setupComplete(.boot)
    }

    func cancelSetup() {
        cancelRequested = true
        setupStatus.pause()
        setupChecklist.requestPause()
    }

    private func setupStage(_ description: String) throws {
        if cancelRequested { throw Failure("setup paused; Start again to resume") }
        if let step = SetupStep(rawValue: description) { setupChecklist.begin(step) }
        setupStatus.begin(description)
        log("setup: \(description)")
    }

    private func perform(_ name: String, _ phase: Phase, steps: [SetupStep] = [],
                         _ body: @escaping () async throws -> Void) {
        guard !busy else {
            log("\(name): skipped, another action is running")
            return
        }
        busy = true
        cancelRequested = false
        setupStatus.finish()
        setupChecklist.reset(steps)
        self.phase = phase
        ready = false
        detail = ""
        let began = Date()
        log("\(name): started")
        Task {
            do {
                try await body()
                setupChecklist.succeed()
                log("\(name): finished in \(Log.duration(since: began))")
            } catch {
                self.phase = .failed
                detail = "\(error)"
                setupChecklist.interrupt(paused: cancelRequested)
                log("\(name): failed after \(Log.duration(since: began)): \(error)")
            }
            setupStatus.finish()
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
        let fm = FileManager.default
        if !fm.isExecutableFile(atPath: paths.limactl.path) {
            if phase != .failed {
                phase = fm.fileExists(atPath: paths.limaHome.appendingPathComponent("substrate/lima.yaml").path)
                    ? .stopped : .notCreated
            }
            return
        }
        if fm.fileExists(atPath: paths.setupIdentity.path),
           !fm.fileExists(atPath: paths.installedImage.path) {
            if phase != .failed { phase = .stopped; detail = "setup incomplete; Start to resume" }
            return
        }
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

    var canModifyResources: Bool {
        phase == .running && !busy && deletingResource == nil && !actorActionInProgress
    }

    func confirmDelete(_ resource: DeletableResource) {
        guard canModifyResources else { return }
        let alert = NSAlert()
        alert.messageText = "Delete \(resource.label)?"
        alert.informativeText = resource.warning
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn, canModifyResources else { return }

        deletingResource = resource
        Task {
            defer { deletingResource = nil }
            log("delete: \(resource.label)")
            let result = await ResourceDeletion(paths: paths).delete(resource)
            await finishResourceAction(result, action: "delete", label: resource.label)
        }
    }

    func performActorAction(_ action: AteAPI.ActorAction, on actor: AteAPI.Actor) {
        guard canModifyResources,
              let current = actors?.first(where: { $0.id == actor.id }),
              AteAPI.ActorAction.applicable(to: current.state) == action else { return }
        actorActionInProgress = true
        Task {
            defer { actorActionInProgress = false }
            log("\(action.rawValue): actor \(current.id)")
            let result = await ateAPI.perform(action, on: current)
            await finishResourceAction(result, action: action.rawValue, label: "actor \(current.id)")
        }
    }

    private func finishResourceAction(_ result: CommandResult, action: String, label: String) async {
        await poll()
        guard result.status != 0 else { return }
        let error = NSAlert()
        error.messageText = "Could not \(action) \(label)"
        error.informativeText = result.status == CommandResult.timedOut
            ? "The request timed out. Check the refreshed table and Show Log; the server may still have completed the action."
            : result.output.trimmingCharacters(in: .whitespacesAndNewlines).ifEmpty("See Show Log for details.")
        error.alertStyle = .warning
        error.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        error.runModal()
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
            log(newImage ? "app: dependencies differ from the instance's; Reset to use them"
                         : "app: the instance uses the pinned dependencies")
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
            perform("watchdog restart", .starting, steps: [.boot]) { [self] in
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
        let (manifest, identity) = try DependencyManifest.load(paths.dependencies)
        let port = (try? String(contentsOf: paths.apiPort, encoding: .utf8)) ?? "assigned on first Start"
        return ["SUBSTRATE_REV": manifest.substrateVersion, "IMAGE_ID": identity, "API_PORT": port]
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
