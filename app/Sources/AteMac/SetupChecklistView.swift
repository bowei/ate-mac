import SwiftUI

struct SetupChecklistView: View {
    let checklist: SetupChecklist

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(checklist.entries) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: entry.state == .completed ? "checkmark.square.fill" : "square")
                            .foregroundStyle(entry.state == .completed ? Color.green : .secondary)
                            .font(.title3)
                        Text(entry.message)
                            .font(.callout)
                            .fontWeight(entry.state == .active ? .semibold : .regular)
                            .foregroundStyle(color(entry.state))
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if entry.state == .active {
                            ProgressView().controlSize(.small)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(entry.message)
                    .accessibilityValue(accessibilityValue(entry.state))
                }
                if let notice = checklist.notice {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Text("Setup").font(.headline)
        }
    }

    private func color(_ state: SetupChecklist.Entry.State) -> Color {
        switch state {
        case .active: return .primary
        case .failed: return .red
        case .paused: return .orange
        case .pending, .completed: return .secondary
        }
    }

    private func accessibilityValue(_ state: SetupChecklist.Entry.State) -> String {
        switch state {
        case .pending: return "Not started"
        case .active: return "In progress"
        case .completed: return "Completed"
        case .paused: return "Paused"
        case .failed: return "Failed"
        }
    }
}
