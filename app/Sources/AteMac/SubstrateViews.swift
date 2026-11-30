import SwiftUI

/// WorkerPools and the components that run actors (everything outside the
/// Substrate and Kubernetes namespaces).
struct WorkersView: View {
    @ObservedObject var controller: Controller
    let stats: GuestStats
    @Binding var selection: GuestStats.Component.ID?

    var body: some View {
        let workers = stats.components(in: .workers)
        if stats.workerPools.isEmpty && workers.isEmpty {
            ContentUnavailableView("No workers", systemImage: "cpu")
        } else {
            VSplitView {
                if !stats.workerPools.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Worker pools").font(.headline).padding([.top, .horizontal], 12)
                        Table(of: GuestStats.WorkerPool.self) {
                            TableColumn("Status") { p in
                                StatusDot(color: p.ready >= p.desired && p.resolved ? .green : .yellow)
                            }
                            .width(44)
                            TableColumn("Namespace") { p in Text(p.namespace) }
                            TableColumn("Pool") { p in Text(p.name).font(.body.monospaced()) }
                            TableColumn("Ready") { p in Text("\(p.ready)/\(p.desired)").monospacedDigit() }
                                .width(min: 50, ideal: 60, max: 80)
                            TableColumn("Sandbox config") { p in Text(p.sandboxConfig) }
                            TableColumn("Resolved") { p in
                                Image(systemName: p.resolved ? "checkmark.circle" : "xmark.circle")
                                    .foregroundStyle(p.resolved ? .green : .red)
                            }
                            .width(min: 60, ideal: 70, max: 80)
                        } rows: {
                            ForEach(stats.workerPools) { pool in
                                TableRow(pool)
                                    .contextMenu {
                                        DeleteResourceButton(controller: controller,
                                            resource: .workerPool(namespace: pool.namespace, name: pool.name))
                                    }
                            }
                        }
                    }
                    .frame(minHeight: 120, idealHeight: 180)
                }
                if !workers.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Worker deployments").font(.headline).padding([.top, .horizontal], 12)
                        ComponentTable(stats: stats, components: workers, showNamespace: true,
                                       selection: $selection, deletionController: controller)
                    }
                    .frame(minHeight: 160)
                }
            }
        }
    }
}

/// Actor templates and actors, from ate-api-server.
struct ActorsView: View {
    @ObservedObject var controller: Controller

    var body: some View {
        if let actors = controller.actors, let templates = controller.templates {
            if actors.isEmpty && templates.isEmpty {
                noActors
            } else {
                VSplitView {
                    if !templates.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Actor templates").font(.headline).padding([.top, .horizontal], 12)
                            Table(of: AteAPI.Template.self) {
                                TableColumn("Golden") { t in
                                    HStack(spacing: 6) {
                                        StatusDot(color: !t.error.isEmpty ? .red : t.goldenReady ? .green : .yellow)
                                        Text(!t.error.isEmpty ? "error" : t.goldenReady ? "ready" : "pending")
                                            .foregroundStyle(.secondary)
                                    }
                                    .help(t.error)
                                }
                                .width(min: 70, ideal: 80, max: 100)
                                TableColumn("Atespace") { t in Text(t.atespace) }
                                TableColumn("Name") { t in Text(t.name).font(.body.monospaced()) }
                                TableColumn("Image") { t in
                                    Text(t.images.joined(separator: ", "))
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(t.images.joined(separator: "\n"))
                                }
                                .width(min: 120, ideal: 280)
                                TableColumn("Age") { t in Text(age(t.created)).monospacedDigit() }
                                    .width(min: 40, ideal: 50, max: 60)
                            } rows: {
                                ForEach(templates) { template in
                                    TableRow(template)
                                        .contextMenu {
                                            DeleteResourceButton(controller: controller,
                                                resource: .actorTemplate(atespace: template.atespace, name: template.name))
                                        }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 120, idealHeight: 180)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Actors").font(.headline).padding([.top, .horizontal], 12)
                        if actors.isEmpty {
                            noActors
                        } else {
                            Table(of: AteAPI.Actor.self) {
                                TableColumn("State") { a in
                                    HStack(spacing: 6) {
                                        StatusDot(color: color(a.state))
                                        Text(a.state.lowercased()).foregroundStyle(.secondary)
                                    }
                                }
                                .width(min: 90, ideal: 110, max: 140)
                                TableColumn("Atespace") { a in Text(a.atespace) }
                                TableColumn("Name") { a in Text(a.name).font(.body.monospaced()) }
                                TableColumn("Template") { a in Text(a.template) }
                                TableColumn("Worker") { a in
                                    Text(a.worker.ifEmpty("–")).font(.caption.monospaced())
                                        .lineLimit(1).truncationMode(.middle)
                                }
                                TableColumn("Age") { a in Text(age(a.created)).monospacedDigit() }
                                    .width(min: 40, ideal: 50, max: 60)
                            } rows: {
                                ForEach(actors) { actor in
                                    TableRow(actor)
                                        .contextMenu {
                                            if let action = AteAPI.ActorAction.applicable(to: actor.state) {
                                                Button(action.title) { controller.performActorAction(action, on: actor) }
                                                    .disabled(!controller.canModifyResources)
                                                Divider()
                                            }
                                            DeleteResourceButton(controller: controller,
                                                resource: .actor(atespace: actor.atespace, name: actor.name))
                                        }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 160)
                }
                .frame(maxWidth: .infinity)
            }
        } else if controller.ready {
            ProgressView("Loading actors…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("Substrate isn't ready", systemImage: "theatermasks")
            } description: {
                Text("Actors appear once every Substrate component is healthy.")
            }
        }
    }

    private var noActors: some View {
        ContentUnavailableView {
            Label("No actors", systemImage: "theatermasks")
        } description: {
            Text("Create one with kubectl-ate create actor. See example/ for building your own.")
        }
    }

    private func color(_ state: String) -> Color {
        switch state {
        case "RUNNING": return .green
        case "SUSPENDED": return .gray
        case "FAILED", "ERROR": return .red
        default: return .yellow
        }
    }
}

struct DeleteResourceButton: View {
    @ObservedObject var controller: Controller
    let resource: DeletableResource

    var body: some View {
        Button("Delete...", role: .destructive) { controller.confirmDelete(resource) }
            .disabled(!controller.canModifyResources)
    }
}

/// Recent warning events across the cluster.
struct EventsTable: View {
    @ObservedObject var controller: Controller
    let events: [GuestStats.Event]
    @State private var selection: GuestStats.Event.ID?

    var body: some View {
        if events.isEmpty {
            ContentUnavailableView("No warning events", systemImage: "checkmark.circle")
        } else {
            VStack(spacing: 0) {
                HStack {
                    Spacer()
                    Button("Mark all as read") { controller.markAllEventsRead() }
                        .disabled(events.allSatisfy { controller.eventReadState.isRead($0) })
                }
                .padding(12)
                Table(events, selection: Binding(get: { selection }, set: { id in
                    selection = id
                    if let event = events.first(where: { $0.id == id }) { controller.markEventRead(event) }
                })) {
                    TableColumn("Read") { e in
                        Image(systemName: controller.eventReadState.isRead(e) ? "checkmark.circle" : "circle.fill")
                            .foregroundStyle(controller.eventReadState.isRead(e) ? Color.secondary : .accentColor)
                            .accessibilityLabel(controller.eventReadState.isRead(e) ? "Read" : "Unread")
                    }
                    .width(44)
                    TableColumn("Last seen") { e in Text("\(age(e.lastSeen)) ago").monospacedDigit() }
                        .width(min: 60, ideal: 70, max: 90)
                    TableColumn("Namespace") { e in Text(e.namespace) }
                        .width(min: 80, ideal: 120)
                    TableColumn("Object") { e in
                        Text(e.object).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                            .help("\(e.kind) \(e.object)")
                    }
                    .width(min: 100, ideal: 200)
                    TableColumn("Reason") { e in
                        Text(e.reason).fontWeight(controller.eventReadState.isRead(e) ? .regular : .bold)
                    }
                    .width(min: 70, ideal: 100)
                    TableColumn("Count") { e in Text("\(e.count)").monospacedDigit() }
                        .width(min: 40, ideal: 50, max: 60)
                    TableColumn("Message") { e in
                        Text(e.message).lineLimit(2).help(e.message)
                    }
                    .width(min: 200, ideal: 400)
                }
                .onChange(of: events) {
                    if let id = selection,
                       events.first(where: { $0.id == id }).map({ !controller.eventReadState.isRead($0) }) ?? true {
                        selection = nil
                    }
                }
            }
        }
    }
}
