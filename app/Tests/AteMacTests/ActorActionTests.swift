import Foundation
import Testing

@testable import AteMac

struct ActorActionTests {
    @Test(arguments: [
        ("RUNNING", AteAPI.ActorAction.suspend as AteAPI.ActorAction?),
        ("SUSPENDED", .resume),
        ("PENDING", nil),
        ("RESUMING", nil),
        ("SUSPENDING", nil),
        ("DELETING", nil),
        ("FAILED", nil),
        ("UNKNOWN", nil),
    ])
    func offersOnlyApplicableActions(state: String, expected: AteAPI.ActorAction?) {
        #expect(AteAPI.ActorAction.applicable(to: state) == expected)
    }

    @Test(arguments: [
        (AteAPI.ActorAction.suspend, "first", 0),
        (.resume, "second", 0),
        (.suspend, "first", 7),
        (.resume, "second", 7),
    ])
    func runsScopedActorCommandsAndPreservesFailures(
        action: AteAPI.ActorAction, atespace: String, exitCode: Int
    ) async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = Paths(resources: dir, state: dir.appendingPathComponent("state with spaces"))
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: paths.binDir, withIntermediateDirectories: true)
        try Data("""
            #!/bin/sh
            printf 'kubeconfig=%s\\n' "$KUBECONFIG"
            printf 'arg=%s\\n' "$@"
            if [ \(exitCode) -ne 0 ]; then printf 'actor action failed\\n' >&2; fi
            exit \(exitCode)
            """.utf8).write(to: paths.kubectlAte)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.kubectlAte.path)
        let actor = AteAPI.Actor(atespace: atespace, name: "hello", template: "template",
                                 state: action == .suspend ? "RUNNING" : "SUSPENDED",
                                 worker: "", created: nil)
        let result = await AteAPI(paths: paths).perform(action, on: actor)
        #expect(result.status == Int32(exitCode))
        let lines = result.output.split(separator: "\n").map(String.init)
        #expect(lines.contains("kubeconfig=\(paths.kubeconfig.path)"))
        let args = lines.filter { $0.hasPrefix("arg=") }.map { String($0.dropFirst(4)) }
        #expect(args == [action.rawValue, "actor", "hello", "-a", atespace])
        if exitCode != 0 { #expect(result.output.contains("actor action failed")) }
    }
}
