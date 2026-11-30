import Foundation

enum DeletableResource: Equatable, Sendable {
    enum WorkerKind: String, Sendable {
        case deployment = "Deployment"
        case daemonSet = "DaemonSet"
        case statefulSet = "StatefulSet"
        case pod = "Pod"
    }

    case worker(namespace: String, kind: WorkerKind, name: String)
    case workerPool(namespace: String, name: String)
    case actorTemplate(atespace: String, name: String)
    case actor(atespace: String, name: String)

    static func worker(_ component: GuestStats.Component) -> Self? {
        guard GuestStats.group(of: component.namespace) == .workers,
              let kind = WorkerKind(rawValue: component.kind) else { return nil }
        return .worker(namespace: component.namespace, kind: kind, name: component.name)
    }

    var label: String {
        switch self {
        case let .worker(namespace, kind, name): return "\(kind.rawValue) \(namespace)/\(name)"
        case let .workerPool(namespace, name): return "worker pool \(namespace)/\(name)"
        case let .actorTemplate(atespace, name): return "actor template \(atespace)/\(name)"
        case let .actor(atespace, name): return "actor \(atespace)/\(name)"
        }
    }

    var warning: String {
        switch self {
        case .worker:
            return "Actors running on this worker may be interrupted. A worker pool or other controller may recreate this resource; delete the worker pool to remove managed workers permanently."
        case .workerPool:
            return "This removes the worker pool and its managed workers. Actors running on them may be interrupted."
        case .actorTemplate:
            return "This deletes the actor template. Delete actors that use it first."
        case .actor:
            return "This permanently deletes the actor and its saved state."
        }
    }
}

struct ResourceDeletion {
    let paths: Paths

    func delete(_ resource: DeletableResource) async -> CommandResult {
        switch resource {
        case let .worker(namespace, kind, name):
            return await deleteKubernetes(kind.rawValue.lowercased(), name: name, namespace: namespace)
        case let .workerPool(namespace, name):
            return await deleteKubernetes("workerpools.ate.dev", name: name, namespace: namespace)
        case let .actorTemplate(atespace, name):
            return await deleteSubstrate("actor-template", name: name, atespace: atespace)
        case let .actor(atespace, name):
            return await deleteSubstrate("actor", name: name, atespace: atespace)
        }
    }

    private func deleteKubernetes(_ kind: String, name: String, namespace: String) async -> CommandResult {
        await Lima(paths: paths).run(
            ["shell", "--tty=false", "--start=false", "--workdir", "/", Lima.instance, "sudo",
             "kubectl", "--kubeconfig=/opt/ate-mac/kubeconfig", "--request-timeout=20s",
             "delete", kind, name, "-n", namespace, "--wait=false", "--ignore-not-found=true"],
            timeout: 30)
    }

    private func deleteSubstrate(_ kind: String, name: String, atespace: String) async -> CommandResult {
        await Command.run(paths.kubectlAte, ["delete", kind, name, "-a", atespace],
                          environment: ["KUBECONFIG": paths.kubeconfig.path],
                          timeout: 30, log: paths.log)
    }
}
