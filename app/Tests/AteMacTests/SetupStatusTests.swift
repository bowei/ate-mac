import Foundation
import Testing
@testable import AteMac

final class StatusMessages: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String] = []

    func append(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        messages.append(message)
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return messages
    }
}

struct SetupStatusTests {
    @Test func checklistTicksOnlyExplicitSuccessAndShowsActiveDetails() {
        var checklist = SetupChecklist()
        checklist.reset(SetupStep.allCases)
        checklist.begin(.lima)
        checklist.update(SetupStatus(stage: SetupStep.lima.rawValue, detail: "received 2 MB"))
        #expect(checklist.entries[0].message == "Downloading Lima: received 2 MB")
        #expect(checklist.entries[0].state == .active)
        checklist.begin(.client)
        #expect(checklist.entries[0].state == .pending)
        checklist.complete(.lima)
        #expect(checklist.entries[0].state == .completed)
        #expect(checklist.entries[0].detail == nil)
        checklist.update(SetupStatus(stage: SetupStep.lima.rawValue, detail: "late download"))
        #expect(checklist.entries[0].detail == nil)
        #expect(checklist.entries[1].state == .active)
        #expect(checklist.entries.dropFirst(2).allSatisfy { $0.state == .pending })
    }

    @Test func checklistRetainsFailureAndPauseWithoutCheckingUnfinishedSteps() {
        for paused in [false, true] {
            var checklist = SetupChecklist()
            checklist.reset([.lima, .client, .boot])
            checklist.complete(.lima)
            checklist.begin(.client)
            checklist.update(SetupStatus(stage: SetupStep.client.rawValue, detail: "checking checksum"))
            if paused { checklist.requestPause() }
            checklist.interrupt(paused: paused)
            #expect(checklist.isIncomplete)
            #expect(checklist.entries[0].state == .completed)
            #expect(checklist.entries[1].state == (paused ? .paused : .failed))
            #expect(checklist.entries[1].message == "Downloading kubectl-ate: checking checksum")
            #expect(checklist.entries[2].state == .pending)
            #expect(checklist.notice != nil)
            checklist.reset([.lima, .client, .boot])
            #expect(checklist.entries.allSatisfy { $0.state == .pending })
            #expect(checklist.notice == nil)
        }
    }

    @Test func checklistExpandsForMissingVMAndCompletesCurrentStepBeforePausing() {
        var checklist = SetupChecklist()
        checklist.reset([.lima, .client, .boot, .readiness])
        checklist.complete(.lima)
        checklist.complete(.client)
        checklist.begin(.vm)
        #expect(checklist.entries.map(\.step) == SetupStep.allCases)
        #expect(checklist.entries[0].state == .completed)
        #expect(checklist.entries[2].state == .active)
        checklist.requestPause()
        checklist.complete(.vm)
        checklist.interrupt(paused: true)
        #expect(checklist.entries[2].state == .completed)
        #expect(checklist.entries.dropFirst(3).allSatisfy { $0.state == .pending })
        #expect(checklist.notice == "Setup paused. Start to resume.")
    }

    @Test func successfulSetupClearsTheChecklistAndUnlocksNavigation() {
        var checklist = SetupChecklist()
        checklist.reset(SetupStep.allCases)
        #expect(checklist.isIncomplete)
        for step in SetupStep.allCases { checklist.complete(step) }
        #expect(checklist.isComplete)
        checklist.succeed()
        #expect(!checklist.isIncomplete)
        #expect(checklist.entries.isEmpty)
        #expect(checklist.notice == nil)
        checklist.reset([.boot, .readiness])
        checklist.complete(.boot)
        checklist.succeed()
        #expect(!checklist.isComplete)
        #expect(!checklist.isIncomplete)
        #expect(checklist.entries.isEmpty)
    }

    @Test func framesCarriageReturnsSplitUTF8AndFinalLines() {
        var lines = OutputLines()
        #expect(lines.append(Data([0x66, 0xc3])) == [])
        #expect(lines.append(Data([0xa9, 13, 10]) + Data("next\r".utf8)) == ["fé", "next"])
        #expect(lines.append(Data("tail".utf8)) == [])
        #expect(lines.finish() == "tail")
        #expect(lines.finish() == nil)
        #expect(lines.append(Data(repeating: 97, count: OutputLines.limit + 1)) == [])
        #expect(lines.append(Data("\nvalid\n".utf8)) == ["valid"])
    }

    @Test func parsesOnlyCuratedOutput() {
        #expect(SetupMessage.parse("ATE_STATUS\tverifying Docker") == "verifying Docker")
        #expect(SetupMessage.parse("\u{1b}[1;36m[step]: deploy_ate_system\u{1b}[0m") == "deploy ate system")
        #expect(SetupMessage.parse("time=\"now\" level=info msg=\"( 1/5) SSH connection (essential)\"")
                == "waiting for SSH")
        #expect(SetupMessage.parse(" • Preparing nodes") == "preparing the Kubernetes node")
        #expect(SetupMessage.parse("abcdef123456: Downloading [==> ] 2.1MB/10MB")
                == "downloading layer abcdef123456: [==> ] 2.1MB/10MB")
        #expect(SetupMessage.parse("Waiting for deployment \"ate-api-server\" rollout to finish: 1 old replicas are pending termination...")
                == "waiting for ate-api-server: 1 old replicas are pending termination...")
        #expect(SetupMessage.parse("client-key-data: private") == nil)
        #expect(SetupMessage.parse("Warning: https://example.test/?token=private") == nil)
        #expect(SetupMessage.parse("[step]: images: https://example.test/?token=private") == nil)
        #expect(SetupMessage.parse("abcdef123456: Downloading credential") == nil)
        #expect(SetupMessage.parse("Waiting for deployment \"ate-api-server\" rollout to finish: 1 token=private") == nil)
        #expect(SetupMessage.parse("ATE_STATUS\tbad\u{0}detail") == nil)
        #expect(SetupMessage.parse("ATE_STATUS\t" + String(repeating: "a", count: 241)) == nil)
    }

    @Test func streamsBeforeExitAndPreservesRawOutput() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let ack = dir.appendingPathComponent("ack")
        let finished = dir.appendingPathComponent("finished")
        let messages = StatusMessages()
        let script = """
        printf 'first\\r'
        i=0
        while [ ! -f "$1" ] && [ "$i" -lt 300 ]; do
          sleep 0.01
          i=$((i + 1))
        done
        : > "$2"
        printf 'last'
        """
        let result = await Command.run(URL(fileURLWithPath: "/bin/sh"),
                                       ["-c", script, "test", ack.path, finished.path],
                                       onOutput: { line in
            if line == "first" {
                messages.append(FileManager.default.fileExists(atPath: finished.path) ? "late" : "live")
                try? Data().write(to: ack)
            } else {
                messages.append(line)
            }
        })
        #expect(result.status == 0)
        #expect(result.output == "first\rlast")
        #expect(messages.values == ["live", "last"])
    }

    @Test(.timeLimit(.minutes(1))) @MainActor
    func coalescesAndRejectsStalePausedAndFinishedCallbacks() async {
        var changes: [SetupStatus?] = []
        var awaiting: CheckedContinuation<Void, Never>?
        var target = ""
        let tracker = SetupStatusTracker(interval: .milliseconds(100)) { value in
            changes.append(value)
            if value?.detail == target {
                awaiting?.resume()
                awaiting = nil
            }
        }
        func receive(_ text: String, using receiver: StatusUpdate) async {
            target = text
            await withCheckedContinuation {
                awaiting = $0
                receiver(text)
            }
        }
        tracker.begin("Downloading")
        let old = tracker.receiver()
        await receive("first", using: old)
        let first = ContinuousClock.now
        old("middle")
        await receive("last", using: old)
        #expect(first.duration(to: .now) >= .milliseconds(80))
        #expect(changes.compactMap { $0?.detail } == ["first", "last"])
        tracker.begin("Booting")
        #expect(tracker.status?.detail == nil)
        old("obsolete")
        await receive("SSH", using: tracker.receiver())
        let boot = tracker.receiver()
        tracker.pause()
        boot("late boot message")
        #expect(tracker.status?.message == "Cancelling after the current setup stage")
        tracker.finish()
        boot("late finished message")
        #expect(tracker.status == nil)
        tracker.begin("Retrying")
        await receive("fresh", using: tracker.receiver())
        let details = changes.compactMap { $0?.detail }
        #expect(!details.contains(where: { $0.hasPrefix("late") || $0 == "obsolete" }))
        #expect(tracker.status?.message == "Retrying: fresh")
        tracker.finish()
    }
}
