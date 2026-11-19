import SwiftUI
import SpamWiseCore
import MailIntegration

/**
 Each Mail account's training folders: create them, see whether each is ready, and turn learning
 from them on or off.

 Meant for a `Form` section, in Settings and in setup.
 */
struct TrainingFoldersContent: View {
  let training: TrainingFoldersModel
  let accounts: [MailAccount]

  var body: some View {
    if !training.isAvailable {
      Text("Training folders are unavailable when SpamWise reads mail over IMAP.")
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("training.unavailable")
    } else if accounts.isEmpty {
      Text("Connect SpamWise to Mail to create training folders.")
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("training.noAccounts")
    } else {
      ForEach(accounts) { account in
        TrainingAccountRows(training: training, account: account)
      }
      if training.creating.isBusy || training.switching.isBusy {
        ProgressView { Text("Working with Mail’s folders…") }.labelsHidden().controlSize(.small)
      }
      OperationStatusView(operation: training.creating, identifier: "training.createStatus")
      OperationStatusView(operation: training.switching, identifier: "training.switchStatus")
    }
  }
}

/// One account's four training folders, or the button that creates them.
private struct TrainingAccountRows: View {
  let training: TrainingFoldersModel
  let account: MailAccount
  @State private var confirmingCreation = false

  private var folders: TrainingFolderSet? { training.folders(for: account.id) }

  var body: some View {
    Text(account.name).font(.headline)
      .confirmationDialog(
        "Create training folders in “\(account.name)”?",
        isPresented: $confirmingCreation,
        titleVisibility: .visible
      ) {
        Button("Create Folders") { training.create(accountID: account.id) }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text(
          "SpamWise creates these folders in Mail, in this account only:\n\(TrainingFoldersModel.plannedPaths.joined(separator: "\n"))"
        )
      }
    if let folders {
      ForEach(folders.entries) { entry in
        TrainingFolderRow(entry: entry, status: training.status(of: entry))
      }
      Toggle(
        "Learn from these folders",
        isOn: Binding(
          get: { folders.enabled },
          set: { training.setEnabled($0, accountID: account.id) }
        )
      )
      .accessibilityIdentifier("training.enabled.\(account.id)")
      Button("Create Missing Folders…") { confirmingCreation = true }
        .disabled(training.creating.isBusy)
    } else {
      Button("Create Training Folders…") { confirmingCreation = true }
        .disabled(training.creating.isBusy)
        .accessibilityIdentifier("training.create.\(account.id)")
    }
  }
}

private struct TrainingFolderRow: View {
  let entry: TrainingFolderSet.Entry
  let status: TrainingFolderStatus

  var body: some View {
    LabeledContent {
      switch status {
        case .found: Text("Ready")
        case .missing: Text("Missing in Mail").foregroundStyle(.orange)
        case .notEmpty: Text("Not empty").foregroundStyle(.orange)
        case .unchecked: Text("Not checked yet").foregroundStyle(.secondary)
      }
    } label: {
      Text(entry.folder.displayName)
      Text(entry.localizedMeaning)
    }
    .accessibilityElement(children: .combine)
  }
}

#Preview("Created") {
  let model = PreviewHelper.foldersModel()
  Form { TrainingFoldersContent(training: model.training, accounts: model.mail.accounts) }
    .formStyle(.grouped)
}
#Preview("Not created") {
  let model = PreviewHelper.accountsModel()
  Form { TrainingFoldersContent(training: model.training, accounts: model.mail.accounts) }
    .formStyle(.grouped)
}
#Preview("No accounts") {
  let model = PreviewHelper.model()
  Form { TrainingFoldersContent(training: model.training, accounts: []) }.formStyle(.grouped)
}
