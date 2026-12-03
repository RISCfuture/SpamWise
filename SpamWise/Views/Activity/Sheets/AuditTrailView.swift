import SwiftUI
import SpamWiseCore

struct AuditTrailView: View {
  let shared: SharedStateModel
  @State private var search = ""
  @Environment(\.dismiss)
  private var dismiss

  private var events: [AuditEvent] {
    shared.state.auditEvents.reversed().filter {
      search.isEmpty || $0.localizedDescription.localizedCaseInsensitiveContains(search)
    }
  }

  var body: some View {
    NavigationStack {
      Table(events) {
        TableColumn("Date") { Text($0.date, format: .activityDate) }
        TableColumn("Policy revision") { Text($0.revision.formatted()) }.width(90)
        TableColumn("Change", value: \.localizedDescription)
      }
      .overlay {
        if events.isEmpty {
          if search.isEmpty {
            ContentUnavailableView(
              "No configuration changes",
              systemImage: "clock.arrow.circlepath",
              description: Text(
                "Changes to rules, additional instructions and learning appear here."
              )
            )
          } else {
            ContentUnavailableView.search(text: search)
          }
        }
      }
      .navigationTitle("Configuration History")
      .searchable(text: $search, prompt: "Search configuration history")
      .toolbar { DoneToolbarItem(dismiss: dismiss, identifier: "audit.done") }
    }
    .frame(minWidth: 700, minHeight: 420)
  }
}

#Preview("Configuration history") {
  let model = PreviewHelper.model()
  model.shared.state.auditEvents = PreviewHelper.auditEvents
  return AuditTrailView(shared: model.shared)
}
#Preview("No changes") { AuditTrailView(shared: PreviewHelper.model().shared) }
