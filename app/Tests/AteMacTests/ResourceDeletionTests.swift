import Foundation
import Testing

@testable import AteMac

struct ResourceDeletionTests {
    @Test(arguments: [
        (DeletableResource.worker(namespace: "first", kind: .deployment, name: "hello"),
         ["delete", "deployment", "hello", "-n", "first"], true),
        (.worker(namespace: "second", kind: .daemonSet, name: "hello"),
         ["delete", "daemonset", "hello", "-n", "second"], true),
        (.worker(namespace: "first", kind: .statefulSet, name: "hello"),
         ["delete", "statefulset", "hello", "-n", "first"], true),
        (.worker(namespace: "first", kind: .pod, name: "hello"),
         ["delete", "pod", "hello", "-n", "first"], true),
        (.workerPool(namespace: "second", name: "hello"),
         ["delete", "workerpools.ate.dev", "hello", "-n", "second"], true),
        (.actorTemplate(atespace: "first", name: "hello"),
         ["delete", "actor-template", "hello", "-a", "first"], false),
        (.actor(atespace: "second", name: "hello"),
         ["delete", "actor", "hello", "-a", "second"], false),
    ])
    func deletesOnlyTheRequestedResourceInItsScope(
        resource: DeletableResource, expected: [String], guest: Bool
    ) async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = Paths(resources: dir, state: dir.appendingPathComponent("state with spaces"))
        defer { try? fm.removeItem(at: dir) }
        for binary in [paths.limactl, paths.kubectlAte] {
            try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("""
                #!/bin/sh
                printf 'kubeconfig=%s\\nlima-home=%s\\n' "$KUBECONFIG" "$LIMA_HOME"
                printf 'arg=%s\\n' "$@"
                """.utf8).write(to: binary)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        }
        let result = await ResourceDeletion(paths: paths).delete(resource)
        #expect(result.status == 0)
        let lines = result.output.split(separator: "\n").map(String.init)
        let args = lines.filter { $0.hasPrefix("arg=") }.map { String($0.dropFirst(4)) }
        if guest {
            #expect(lines.contains("lima-home=\(paths.limaHome.path)"))
            #expect(args == [
                "shell", "--tty=false", "--start=false", "--workdir", "/", "substrate", "sudo",
                "kubectl", "--kubeconfig=/opt/ate-mac/kubeconfig", "--request-timeout=20s",
            ] + expected + ["--wait=false", "--ignore-not-found=true"])
        } else {
            #expect(lines.contains("kubeconfig=\(paths.kubeconfig.path)"))
            #expect(args == expected)
        }
    }

    @Test func doesNotOfferWorkerDeletionForSystemComponentsOrUnknownKinds() {
        func component(_ namespace: String, _ kind: String) -> GuestStats.Component {
            GuestStats.Component(namespace: namespace, kind: kind, name: "hello",
                                 desired: 1, ready: 1, updated: 1, created: Date(),
                                 health: .healthy, detail: "")
        }
        #expect(DeletableResource.worker(component("ate-system", "Deployment")) == nil)
        #expect(DeletableResource.worker(component("kube-system", "Deployment")) == nil)
        #expect(DeletableResource.worker(component("ate-hello", "Namespace")) == nil)
        #expect(DeletableResource.worker(component("ate-hello", "Deployment")) ==
                .worker(namespace: "ate-hello", kind: .deployment, name: "hello"))
    }

    @Test func reportsDeletionFailuresInsteadOfTreatingThemAsSuccess() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paths = Paths(resources: dir, state: dir)
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: paths.binDir, withIntermediateDirectories: true)
        try Data("#!/bin/sh\nprintf 'template is still in use\\n' >&2\nexit 7\n".utf8).write(to: paths.kubectlAte)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: paths.kubectlAte.path)
        let result = await ResourceDeletion(paths: paths).delete(.actorTemplate(atespace: "first", name: "hello"))
        #expect(result.status == 7)
        #expect(result.output.contains("template is still in use"))
    }
}
