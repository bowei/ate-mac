import Foundation

enum SetupStep: String, CaseIterable, Identifiable {
    case lima = "Downloading Lima"
    case client = "Downloading kubectl-ate"
    case vm = "Downloading Ubuntu and creating the VM"
    case boot = "Booting Ubuntu"
    case installer = "Downloading the Substrate installer"
    case tools = "Installing Docker and guest tools"
    case cluster = "Creating Kubernetes and downloading its node image"
    case substrate = "Installing Substrate and pulling its images"
    case readiness = "Checking Substrate readiness"
    case finalize = "Finalizing setup"

    var id: Self { self }
}

struct SetupChecklist {
    struct Entry: Identifiable {
        enum State { case pending, active, completed, paused, failed }
        let step: SetupStep
        var state: State = .pending
        var detail: String?
        var id: SetupStep { step }
        var message: String {
            guard let detail else { return step.rawValue }
            return "\(step.rawValue): \(detail)"
        }
    }

    private(set) var entries: [Entry] = []
    private(set) var notice: String?
    var isComplete: Bool {
        !entries.isEmpty && entries.allSatisfy { $0.state == .completed }
    }
    var isIncomplete: Bool { !entries.isEmpty && !isComplete }

    mutating func reset(_ steps: [SetupStep] = []) {
        entries = steps.map { Entry(step: $0) }
        notice = nil
    }

    mutating func begin(_ step: SetupStep) {
        if !entries.isEmpty && !entries.contains(where: { $0.step == step }) {
            let previous = Dictionary(uniqueKeysWithValues: entries.map { ($0.step, $0) })
            entries = SetupStep.allCases.map { previous[$0] ?? Entry(step: $0) }
        }
        for index in entries.indices {
            if entries[index].state == .active {
                entries[index].state = .pending
                entries[index].detail = nil
            }
            if entries[index].step == step {
                entries[index].state = .active
                entries[index].detail = nil
            }
        }
    }

    mutating func complete(_ step: SetupStep) {
        guard let index = entries.firstIndex(where: { $0.step == step }) else { return }
        entries[index].state = .completed
        entries[index].detail = nil
    }

    mutating func update(_ status: SetupStatus?) {
        guard let status, let step = SetupStep(rawValue: status.stage),
              let index = entries.firstIndex(where: { $0.step == step && $0.state == .active }) else { return }
        entries[index].detail = status.detail
    }

    mutating func requestPause() {
        notice = "Pausing after the current step."
    }

    mutating func interrupt(paused: Bool) {
        notice = paused ? "Setup paused. Start to resume." : "Setup failed. See Show Log, then Start to retry."
        for index in entries.indices where entries[index].state == .active {
            entries[index].state = paused ? .paused : .failed
        }
    }

    mutating func succeed() {
        reset()
    }
}
