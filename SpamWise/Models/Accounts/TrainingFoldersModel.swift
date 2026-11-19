import Foundation
import Observation
import SpamWiseCore
import MailIntegration

/// How one training folder stands in Mail.
enum TrainingFolderStatus: Equatable {
  /// Mail lists the folder and it was empty when training was set up.
  case found
  /// Mail's latest folder list lacks the folder, so it isn't processed.
  case missing
  /// The folder holds mail, so training can't tell earlier placements from new ones.
  case notEmpty
  /// Mail's folders haven't been listed yet.
  case unchecked
}

/// The four training folders of each Mail account: creating them, and turning learning from them on or off.
@MainActor
@Observable
final class TrainingFoldersModel {
  /// The localized paths the four folders take in an account, for confirmation.
  static var plannedPaths: [String] {
    TrainingFolders.leafNames.map { "\(TrainingFolderSet.parentName) / \($0)" }
  }

  /// Creating an account's folders, including the check that they are empty.
  let creating = TrackedOperation()
  /// Turning an account's training on or off, and reading Mail's folder list.
  let switching = TrackedOperation()
  /// Folders Mail reported at the latest read.
  private(set) var listedFolders: [MailFolder] = []
  @ObservationIgnored private let services: AppServices
  @ObservationIgnored private let shared: SharedStateModel

  /// Whether the selected transport can create and read training folders; IMAP can't.
  var isAvailable: Bool { shared.settings.advancedOptions.transport != .imap }

  init(services: AppServices, shared: SharedStateModel) {
    self.services = services
    self.shared = shared
  }

  /// The folders saved for `accountID`, or nil before they are created.
  func folders(for accountID: String) -> TrainingFolderSet? {
    shared.settings.mailOptions.trainingFolders[accountID]
  }

  /// How `entry`'s folder stands in Mail.
  func status(of entry: TrainingFolderSet.Entry) -> TrainingFolderStatus {
    if !listedFolders.isEmpty, !listedFolders.contains(entry.folder) { return .missing }
    if !entry.baselineValidated { return .notEmpty }
    return listedFolders.isEmpty ? .unchecked : .found
  }

  /// Rereads Mail's folders so each folder's status is current.
  func refresh() {
    guard isAvailable else { return }
    switching.run(retryable: true) { [self] in
      listedFolders = try await services.appleMail.folders()
      return nil
    }
  }

  /// Creates `accountID`'s training folders in Mail, if missing, and saves them turned off.
  func create(accountID: String) {
    creating.run { [self] in
      try await TrainingFolders.create(
        accountID: accountID,
        source: services.appleMail,
        store: services.requireStore()
      )
      listedFolders = try await services.appleMail.folders()
      return String(localized: "Training folders are ready. Turn training on to start learning.")
    }
  }

  /// Turns learning from `accountID`'s training folders on or off.
  func setEnabled(_ enabled: Bool, accountID: String) {
    if !creating.isBusy { creating.status = nil }
    switching.run { [self] in
      try await TrainingFolders.setEnabled(
        enabled,
        accountID: accountID,
        source: services.appleMail,
        store: services.requireStore()
      )
      return nil
    }
  }
}

extension TrainingFolderSet.Entry {
  /// What placing a message in this folder means, in the user's words.
  var localizedMeaning: String {
    switch intent {
      case .unwantedSender: String(localized: "Block this sender; teach nothing else")
      case .unwantedMarketing: String(localized: "Junk this kind of mail from this sender")
      case .spam: String(localized: "Bulk junk from nobody you know")
      case .phishing: String(localized: "Mail trying to trick you")
      case .good: String(localized: "Mail you want")
    }
  }
}
