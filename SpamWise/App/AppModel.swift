public import Observation
import SwiftUI
import AppIntents
import UniformTypeIdentifiers
import SpamWiseCore
import MailIntegration

/**
 The feature models behind every SpamWise window, menu and App Intent.

 Each feature model receives only the services and models it depends on; views take the narrow
 model they need. This type composes them and runs the background monitor that keeps shared
 state current and starts automatic mail checks.
 */
@MainActor
@Observable
public final class AppModel {
  private static let monitorInterval: Duration = .seconds(3)
  let services: AppServices
  let shared: SharedStateModel
  let settings: SettingsModel
  let router = ActivityRouter()
  let mail: MailConnectionModel
  let imap: IMAPConnectionModel
  let relationships: RelationshipsModel
  let preferences: PreferencesModel
  let scanning: ScanCoordinator
  let activity: ActivityModel
  let corrections: CorrectionsModel
  let junkReview: JunkReviewModel
  let messages: MessageAccessModel
  let rules: RulesModel
  let folders: FolderPlansModel
  let training: TrainingFoldersModel
  let olderMail: OlderMailModel
  let corpus: CorpusModel
  let backup: BackupModel
  let notifications: NotificationsModel
  let credentials: CredentialsModel
  let trust: AuthenticationTrustModel
  let recovery: StorageRecoveryModel
  /// A background problem outside any user operation, such as a fixture that failed to load.
  private(set) var backgroundFailure: OperationFailure?
  /// What a URL, file or notification asked Activity to show, until the scenes show it.
  private(set) var windowRequest: ActivityWindowRequest?
  @ObservationIgnored private var monitoring: Task<Void, Never>?

  /// Whether the user can act on mail: setup is finished and shared storage is open.
  var canCorrectMail: Bool { shared.settings.onboardingComplete && services.storageReady }

  /// Creates the models over `services`; without a store, Activity shows `activityFixtures`.
  init(services: AppServices, activityFixtures: [DecisionRecord] = []) {
    self.services = services
    let shared = SharedStateModel(store: services.store, reportsMissingStore: !services.uiTesting)
    self.shared = shared
    settings = SettingsModel(shared: shared)
    mail = MailConnectionModel(services: services, shared: shared)
    imap = IMAPConnectionModel(services: services, shared: shared)
    relationships = RelationshipsModel(services: services, shared: shared)
    preferences = PreferencesModel(
      services: services,
      shared: shared,
      settings: settings,
      mail: mail
    )
    scanning = ScanCoordinator(
      services: services,
      shared: shared,
      mail: mail,
      relationships: relationships
    )
    activity =
      services.store.map { ActivityModel(store: $0, shared: shared) }
      ?? ActivityModel(fixtures: activityFixtures, shared: shared)
    corrections = CorrectionsModel(services: services, settings: settings)
    junkReview = JunkReviewModel(services: services, mail: mail, shared: shared)
    messages = MessageAccessModel(services: services)
    rules = RulesModel(services: services, shared: shared)
    folders = FolderPlansModel(services: services, shared: shared, mail: mail)
    training = TrainingFoldersModel(services: services, shared: shared)
    olderMail = OlderMailModel(services: services, shared: shared)
    corpus = CorpusModel(services: services, shared: shared)
    backup = BackupModel(services: services)
    notifications = NotificationsModel(services: services, shared: shared)
    credentials = CredentialsModel(services: services)
    trust = AuthenticationTrustModel(services: services, shared: shared)
    recovery = StorageRecoveryModel(services: services, shared: shared)
    notifications.onOpen { [weak self] in self?.showActivity(presenting: $0) }
  }

  /**
   Creates the model a launched app runs on, makes it available to App Intents
   and starts monitoring Mail.

   ``SpamWiseAppDelegate`` calls this once, as the app starts.
   */
  static func launch() -> AppModel {
    let model = AppModel(services: .launched())
    unsafe AppDependencyManager.shared.add(dependency: model)
    model.startMonitoring()
    return model
  }

  /// Whether `url` is the Mail rule's request to check mail, which shows no window.
  static func isInboxCheck(_ url: URL) -> Bool {
    url.scheme == "spamwise" && url.host == "check-inbox"
  }

  private static func isBackup(_ url: URL) -> Bool {
    let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
    return type?.conforms(to: .spamWiseBackup) == true
  }

  /**
   Finishes setup and starts automatic filtering from now for the accounts in scope; does nothing
   until shared storage has been read.
   */
  func finishSetup() {
    guard shared.isStorageReadable else { return }
    settings.completeOnboarding()
    let scope = shared.settings.mailOptions.accountIDs
    scanning.startInboxFiltering(
      for: mail.accounts.filter { scope?.contains($0.id) ?? true },
      replacing: false
    )
  }

  /**
   Handles a URL opened from outside SpamWise: a `spamwise://` URL, such as the Mail rule
   script's, or a backup opened in Finder.

   `check-inbox` checks mail without showing a window. `review` and `activity` bring Activity
   forward, `review` with the digest, and a backup opens Restore from Backup.
   */
  func handle(_ url: URL) {
    if url.isFileURL {
      if Self.isBackup(url) { showActivity(presenting: .backup(.restore)) }
      return
    }
    guard url.scheme == "spamwise" else { return }
    switch url.host {
      case "check-inbox": scanning.requestInboxCheck()
      case "review": showActivity(presenting: .digest)
      case "activity": showActivity()
      default: return
    }
  }

  /// Asks the scenes to bring Activity forward, presenting `sheet` in it when given.
  func showActivity(presenting sheet: ActivitySheet? = nil) {
    windowRequest = ActivityWindowRequest(sheet: sheet)
  }

  /// Takes the pending window request, which the caller then shows.
  func takeWindowRequest() -> ActivityWindowRequest? {
    defer { windowRequest = nil }
    return windowRequest
  }

  /// Saves every edit still waiting to be saved: settings drafts and trust exclusions.
  func savePendingEdits() async {
    await settings.savePendingEdits()
    await relationships.commitTrustExclusions().value
  }
}

/// Activity, and the sheet to present in it, as a URL, file or notification asked to show them.
struct ActivityWindowRequest: Equatable {
  /// The sheet to present, or nil for the Activity window alone.
  let sheet: ActivitySheet?
}

extension AppModel {
  private var canMonitorMail: Bool { !services.uiTesting && shared.settings.onboardingComplete }

  func startMonitoring() {
    guard monitoring == nil else { return }
    monitoring = Task { [self] in
      await withDiscardingTaskGroup { group in
        if !services.uiTesting { group.addTask { await self.scanning.monitorNetwork() } }
        await monitor()
      }
    }
  }

  private func monitor() async {
    await seedUITestFixture()
    await shared.refresh()
    while !Task.isCancelled {
      try? await Task.sleep(for: Self.monitorInterval)
      guard !Task.isCancelled else { return }
      await shared.refresh()
      await mail.refreshAutomationStatus()
      await credentials.checkProviderKeyIfDue(for: shared.settings.advancedOptions.backend)
      guard canMonitorMail else { continue }
      await notifications.deliverIfEnabled()
      await relationships.refreshContactsIfDue()
      scanning.scanIfDue()
    }
  }

  private func seedUITestFixture() async {
    #if DEBUG
      guard services.uiTesting, let store = services.store else { return }
      do {
        try await UITestFixture.seed(arguments: ProcessInfo.processInfo.arguments, in: store)
      } catch {
        backgroundFailure = OperationFailure(
          message: String(localized: "Correction fixture could not be loaded.")
        )
      }
    #endif
  }
}
