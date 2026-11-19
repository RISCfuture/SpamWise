import SwiftUI
import UniformTypeIdentifiers
import SpamWiseCore

/// The Rules settings tab: sender, category and content rules, one kind at a time.
struct RuleEditorView: View {
  let rules: RulesModel
  let shared: SharedStateModel
  @State private var kind = RuleKind.sender

  var body: some View {
    VStack(alignment: .leading) {
      HStack {
        Picker("Rules", selection: $kind) {
          Text("Sender Rules").tag(RuleKind.sender)
          Text("Category Rules").tag(RuleKind.category)
          Text("Content Rules").tag(RuleKind.content)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .frame(maxWidth: .infinity)
        .accessibilityIdentifier("rules.kind")
        HelpButton(page: "rules")
      }
      switch kind {
        case .sender: SenderRulesPane(rules: rules, shared: shared)
        case .category: CategoryRulesPane(rules: rules)
        case .content: ContentRulesPane(rules: rules, shared: shared)
      }
    }
    .padding()
  }
}

/// The kinds of rule the Rules tab lists.
private enum RuleKind: Hashable {
  case sender, category, content
}

/// Sender rules: a table with add, edit, remove and transfer.
private struct SenderRulesPane: View {
  let rules: RulesModel
  let shared: SharedStateModel
  @State private var selection: Set<SenderRule.ID> = []
  @State private var editor: RuleEditing?
  @State private var removing: Set<SenderRule.ID> = []
  @State private var importing = false
  @State private var exporting = false
  @State private var document = RulesDocument(data: Data())
  @State private var transferStatus: OperationStatus?

  private var sortedRules: [SenderRule] { shared.state.rules.sorted { $0.value < $1.value } }

  var body: some View {
    VStack(alignment: .leading) {
      Text(
        "A rule for an address wins over a rule for its domain. Allow rules apply only to mail SpamWise can verify."
      )
      .foregroundStyle(.secondary).accessibilityIdentifier("settings.rules.content")
      SenderRuleTable(
        rules: sortedRules,
        selection: $selection,
        edit: edit,
        remove: { removing = $0 }
      )
      HStack {
        Button("Add Rule…") { editor = RuleEditing(rule: nil) }
          .accessibilityIdentifier("rules.add")
        Button("Edit…") { edit(selection) }
          .disabled(selection.count != 1).accessibilityIdentifier("rules.edit")
        Button("Remove…", role: .destructive) { removing = selection }
          .disabled(selection.isEmpty).accessibilityIdentifier("rules.remove")
        if rules.senderRules.isBusy {
          ProgressView { Text("Updating sender rules…") }.labelsHidden().controlSize(.small)
        }
        Spacer()
        Menu("Transfer Rules") {
          Button("Import Rules…") { importing = true }
          Button("Export Rules…") { exportRules() }.disabled(sortedRules.isEmpty)
        }
        .fixedSize()
      }
      .confirmationDialog(
        "Import these sender rules?",
        isPresented: Binding(
          get: { rules.pendingImport != nil },
          set: { if !$0 { rules.cancelSenderRuleImport() } }
        ),
        titleVisibility: .visible,
        presenting: rules.pendingImport
      ) { preview in
        Button("Import Rules") { rules.importSenderRules(preview) }
          .accessibilityIdentifier("rules.import.confirm")
        Button("Cancel", role: .cancel) { rules.cancelSenderRuleImport() }
      } message: { preview in
        Text(preview.localizedSummary)
      }
      OperationStatusView(operation: rules.senderRules)
      StatusLabel(status: transferStatus)
    }
    .sheet(item: $editor) { editing in RuleFormView(rules: rules, rule: editing.rule) }
    .confirmationDialog(
      removalTitle,
      isPresented: Binding(get: { !removing.isEmpty }, set: { if !$0 { removing = [] } })
    ) {
      Button("Remove", role: .destructive) {
        rules.removeSenderRules(removing)
        selection.subtract(removing)
      }
      .accessibilityIdentifier("rules.remove.confirm")
    } message: {
      Text(removalMessage)
    }
    .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
      if case .success(let url) = result { rules.previewSenderRuleImport(from: url) }
    }
    .fileExporter(
      isPresented: $exporting,
      document: document,
      contentType: .json,
      defaultFilename: "SpamWise-rules"
    ) { transferStatus = ExportResult.status(of: $0, failure: "Rules couldn’t be exported.") }
  }

  /// The rule being removed, when there is exactly one.
  private var removedRule: SenderRule? {
    guard removing.count == 1, let id = removing.first else { return nil }
    return shared.state.rules.first { $0.id == id }
  }

  private var removalTitle: String {
    guard let rule = removedRule else {
      return String(localized: "Remove \(removing.count) rules?")
    }
    return String(localized: "Remove the rule for \(rule.value)?")
  }

  private var removalMessage: String {
    guard removedRule?.scope == .address else {
      return String(
        localized:
          "SpamWise decides new mail from these senders without the rule. Mail already filtered stays where it is."
      )
    }
    return String(
      localized:
        "SpamWise decides new mail from this sender without the rule. Mail already filtered stays where it is."
    )
  }

  private func edit(_ ids: Set<SenderRule.ID>) {
    guard ids.count == 1, let rule = shared.state.rules.first(where: { ids.contains($0.id) })
    else { return }
    editor = RuleEditing(rule: rule)
  }

  private func exportRules() {
    do {
      document = RulesDocument(data: try rules.exportedSenderRules())
      exporting = true
    } catch {
      transferStatus = .failure(OperationFailure(error))
    }
  }
}

/// The rule a form edits, or a new rule.
private struct RuleEditing: Identifiable {
  let id = UUID()
  let rule: SenderRule?
}

private struct SenderRuleTable: View {
  let rules: [SenderRule]
  @Binding var selection: Set<SenderRule.ID>
  let edit: (Set<SenderRule.ID>) -> Void
  let remove: (Set<SenderRule.ID>) -> Void

  var body: some View {
    Table(rules, selection: $selection) {
      TableColumn("Sender", value: \.value)
      TableColumn("Applies To") { rule in Text(rule.scope.localizedTitle) }.width(120)
      TableColumn("Action") { rule in
        Text(rule.disposition.localizedTitle)
          .accessibilityIdentifier(
            "settings.rule.\(rule.scope.rawValue).\(rule.value).\(rule.disposition.rawValue)"
          )
      }.width(80)
    }
    .contextMenu(forSelectionType: SenderRule.ID.self) { ids in
      if ids.count == 1 { Button("Edit…") { edit(ids) } }
      if !ids.isEmpty { Button("Remove…", role: .destructive) { remove(ids) } }
    } primaryAction: { ids in
      edit(ids)
    }
    .onDeleteCommand { if !selection.isEmpty { remove(selection) } }
    .overlay {
      if rules.isEmpty {
        ContentUnavailableView(
          "No Sender Rules",
          systemImage: "line.3.horizontal.decrease",
          description: Text("Add an address or domain to always allow or block its mail.")
        )
      }
    }
  }
}

extension RuleImportPreview {
  /// How many Block rules that would become Allow rules the summary names.
  private static let namedBlockLimit = 5

  /// What importing the archive changes, for the import confirmation.
  fileprivate var localizedSummary: String {
    var lines = [
      String(localized: "New rules: \(added)"),
      String(localized: "Rules that change: \(replaced)"),
      String(localized: "Rules already saved: \(unchanged)")
    ]
    if categoryRuleCount > 0 {
      lines.append(String(localized: "Category rules: \(categoryRuleCount)"))
    }
    if !blocksToAllow.isEmpty { lines.append(blocksToAllowSummary) }
    return lines.joined(separator: "\n")
  }

  private var blocksToAllowSummary: String {
    let named = Array(blocksToAllow.prefix(Self.namedBlockLimit)).formatted(.list(type: .and))
    return blocksToAllow.count > Self.namedBlockLimit
      ? String(
        localized: "\(blocksToAllow.count) Block rules become Allow rules, including \(named)."
      )
      : String(localized: "These Block rules become Allow rules: \(named).")
  }
}

#Preview("Rules") {
  let model = PreviewHelper.model()
  RuleEditorView(rules: model.rules, shared: model.shared)
}
#Preview("Empty rules") {
  let model = PreviewHelper.model(empty: true)
  RuleEditorView(rules: model.rules, shared: model.shared)
}
