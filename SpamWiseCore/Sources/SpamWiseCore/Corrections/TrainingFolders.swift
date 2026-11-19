public import Foundation

/// Failures that prevent a training-folder placement from being applied.
public protocol TrainingFolderFailure: Error {}

/// Why a placement in a training folder was not applied as a correction.
public enum TrainingFolderError: TrainingFolderFailure, Sendable, Equatable, LocalizedError {
  /// Filtering is paused, or the training folder is missing, turned off or has no validated empty baseline.
  case planInactive
  /// The message is not in the training folder, or its intent differs from the folder's.
  case placementMismatch
  /// The placement was already applied or recorded.
  case alreadyClaimed
  /// A training folder already holds mail, so earlier placements cannot be told apart.
  case notEmpty(folder: String)
  /// The account has no training folders yet.
  case notCreated
  /// A general description of the skipped placement.
  public var errorDescription: String? {
    String(localized: "The training folder placement couldn’t be applied.", bundle: .module)
  }
  /// The condition that skipped this placement.
  public var failureReason: String? {
    switch self {
      case .planInactive:
        String(
          localized: "Filtering is paused, or the training folders are off or unvalidated.",
          bundle: .module
        )
      case .placementMismatch:
        String(
          localized: "The message isn’t in a training folder for this kind of correction.",
          bundle: .module
        )
      case .alreadyClaimed:
        String(localized: "This placement was already applied.", bundle: .module)
      case .notEmpty(let folder):
        String(localized: "The folder “\(folder)” isn’t empty.", bundle: .module)
      case .notCreated:
        String(localized: "This account has no training folders yet.", bundle: .module)
    }
  }
  /// What the user can do about it.
  public var recoverySuggestion: String? {
    switch self {
      case .notEmpty:
        String(
          localized:
            "Move its messages elsewhere so the folder is empty, then turn training on again.",
          bundle: .module
        )
      case .notCreated: String(localized: "Create the training folders first.", bundle: .module)
      case .planInactive, .placementMismatch, .alreadyClaimed: nil
    }
  }
}

/// Deliberate placement processing restricted to explicitly enabled, initially empty training folders.
public enum TrainingFolders {
  /// Health note for a training folder whose traversal found more messages than SpamWise tracks.
  public static var observationLimitNote: String {
    String(
      localized: "The training folder holds more messages than SpamWise tracks.",
      bundle: .module
    )
  }
  /// The names of the four folders, in ``TrainingFolderSet/intents`` order.
  public static var leafNames: [String] { TrainingFolderSet.intents.map(leafName(for:)) }
  /// Stable correction claim for one observed placement.
  public static func key(planID: String, identity: MessageIdentity) -> String {
    planID + ":" + identity.key
  }
  /// The localized name of the folder for `intent`, inside the `SpamWise` folder.
  public static func leafName(for intent: CorrectionIntent) -> String {
    switch intent {
      case .unwantedSender: String(localized: "Train as Unwanted Sender", bundle: .module)
      case .unwantedMarketing: String(localized: "Train as Unwanted Marketing", bundle: .module)
      case .spam: String(localized: "Train as Spam", bundle: .module)
      case .phishing: String(localized: "Train as Phishing", bundle: .module)
      case .good: preconditionFailure("Good has no training folder")
    }
  }
  /**
   The claim for one placement, or nil when it does not come from a training folder.

   The folder must belong to an enabled set with a validated empty baseline, the message must
   be in it, and `intent` must be the folder's.
   */
  static func claimKey(
    planID: String?,
    intent: CorrectionIntent?,
    identity: MessageIdentity,
    state: AppState
  ) throws(TrainingFolderError) -> String? {
    guard let planID else { return nil }
    guard !state.settings.paused,
      let entry = state.settings.mailOptions.trainingFolders.values.lazy
        .filter(\.enabled).compactMap({ $0.entry(forFolderID: planID) }).first,
      entry.baselineValidated
    else { throw .planInactive }
    guard entry.folder.accountID == identity.accountID,
      entry.folder.path.last == identity.mailbox, entry.intent == intent
    else { throw .placementMismatch }
    let key = key(planID: planID, identity: identity)
    guard state.trainingClaims[key] == nil else { throw .alreadyClaimed }
    return key
  }
  /**
   Records a placement that could not be applied as a correction, claiming it so later sweeps
   skip it.

   The claim is released like any other once the message leaves the folder, so placing it there
   again retries it. A placement that already holds a claim keeps it.
   */
  public static func recordFailure(
    _ envelope: MailEnvelope,
    planID: String,
    reason: DecisionReason,
    detail: String,
    store: Store
  ) async throws {
    let key = key(planID: planID, identity: envelope.identity)
    try await StateRepository.update(store, loading: StateSlices([.training])) { state in
      guard state.trainingClaims[key] == nil else { return }
      var record = DecisionRecord(
        identity: envelope.identity,
        decision: .init(label: nil, action: .none, reason: reason),
        outcome: .unclassified,
        path: .selection,
        revision: state.revision
      )
      record.actionError = detail
      state.record(record)
      state.trainingClaims[key] = record.id
    }
  }
  /**
   Records the placements on one page of a training folder's traversal, and at its end releases
   the claims of placements the traversal no longer found.

   A claim is released once nothing more can come of its correction, so placing the message in
   the folder again applies it again; that includes a correction whose move failed before any
   command was sent. Claims stay while their correction awaits dispatch or a move recheck, or
   when its move may have been sent without being confirmed, and every claim stays after a
   traversal that met unreadable messages or more messages than SpamWise tracks.

   - Parameters:
     - identities: The messages on the page.
     - planID: The training plan whose folder was read.
     - sweepComplete: Whether the page ends the traversal.
     - canReleaseClaims: Whether the traversal read every message in the folder.
     - settling: Records whose moves are still to be rechecked after their settling window.
     - store: The store holding the claims.
   - Returns: Whether the traversal has found more messages than SpamWise tracks.
   */
  @discardableResult
  public static func observe(
    _ identities: [MessageIdentity],
    planID: String,
    sweepComplete: Bool,
    canReleaseClaims: Bool = true,
    settling: Set<UUID> = [],
    store: Store
  ) async throws -> Bool {
    try await StateRepository.transaction(store) { transaction in
      try transaction.load(StateSlices([.training]))
      let claimed = Set(
        transaction.state.trainingClaims.filter { $0.key.hasPrefix(planID + ":") }.values
      )
      if sweepComplete { try transaction.load(StateSlices(records: .only(claimed))) }
      let overflowed = transaction.state.observeTraining(
        identities.map { key(planID: planID, identity: $0) },
        planID: planID,
        sweepComplete: sweepComplete,
        canReleaseClaims: canReleaseClaims,
        settling: settling
      )
      try transaction.commit()
      return overflowed
    }
  }
}

extension TrainingFolders {
  /**
   Creates an account's four training folders in Mail, if they don't exist, and saves them turned off.

   Each folder is checked for being empty, which the folder's status shows; turning training on
   checks again, so that mail already in a folder is never mistaken for a new placement. Folders SpamWise already saved for the account keep their enabled state and
   validated baselines.

   - Throws: The source's failure to create or resolve the folders, including a name that
     another mailbox of the account already uses.
   */
  @discardableResult
  public static func create(accountID: String, source: any MailSweepSource, store: Store)
    async throws -> TrainingFolderSet
  {
    let folders = try await source.createFolders(
      accountID: accountID,
      parent: TrainingFolderSet.parentName,
      leaves: leafNames
    )
    let existing = try await StateRepository.load(store, StateSlices()).settings.mailOptions
      .trainingFolders[accountID]
    var entries = zip(TrainingFolderSet.intents, folders).map {
      TrainingFolderSet.Entry(intent: $0, folder: $1)
    }
    for index in entries.indices {
      let kept = existing?.entry(forFolderID: entries[index].id)?.baselineValidated == true
      entries[index].baselineValidated =
        kept ? true : try await isEmpty(entries[index], source: source)
    }
    var set = TrainingFolderSet(entries: entries)
    set.enabled = existing?.enabled ?? false
    let saved = set
    try await StateRepository.editSettings(store) {
      $0.mailOptions.trainingFolders[accountID] = saved
    }
    return saved
  }

  /**
   Turns automatic processing of an account's training folders on or off.

   Turning it on from off first checks that every folder is empty now, whatever an earlier check
   found; turning it off forgets the folders' claims and observations.

   - Throws: ``TrainingFolderError/notCreated`` without a saved set, or
     ``TrainingFolderError/notEmpty(folder:)``.
   */
  public static func setEnabled(
    _ enabled: Bool,
    accountID: String,
    source: any MailSweepSource,
    store: Store
  ) async throws {
    guard
      var set = try await StateRepository.load(store, StateSlices()).settings.mailOptions
        .trainingFolders[accountID]
    else { throw TrainingFolderError.notCreated }
    if enabled {
      if !set.enabled {
        for index in set.entries.indices {
          guard try await isEmpty(set.entries[index], source: source) else {
            throw TrainingFolderError.notEmpty(folder: set.entries[index].folder.displayName)
          }
          set.entries[index].baselineValidated = true
        }
      }
    } else {
      for index in set.entries.indices { set.entries[index].baselineValidated = false }
    }
    set.enabled = enabled
    try await save(set, accountID: accountID, forgetting: enabled ? [] : set.entries, store: store)
  }

  /// Removes an account's saved training folders and their claims; the folders and their mail stay in Mail.
  public static func remove(accountID: String, store: Store) async throws {
    guard
      let set = try await StateRepository.load(store, StateSlices()).settings.mailOptions
        .trainingFolders[accountID]
    else { throw TrainingFolderError.notCreated }
    try await save(nil, accountID: accountID, forgetting: set.entries, store: store)
  }

  private static func isEmpty(_ entry: TrainingFolderSet.Entry, source: any MailSweepSource)
    async throws -> Bool
  {
    try await source.folderPage(entry.folder, offset: 0, limit: 1, since: nil).total == 0
  }

  private static func save(
    _ set: TrainingFolderSet?,
    accountID: String,
    forgetting entries: [TrainingFolderSet.Entry],
    store: Store
  ) async throws {
    let folderIDs = entries.map(\.id)
    try await StateRepository.editSettings(
      store,
      { $0.mailOptions.trainingFolders[accountID] = set },
      alongside: StateSlices([.training]),
      applying: { state in folderIDs.forEach { state.forgetTraining(of: $0) } }
    )
  }
}

extension AppState {
  /// Records observed placement keys up to the retention limit, returning whether any were left out.
  fileprivate mutating func observeTraining(
    _ keys: [String],
    planID: String,
    sweepComplete: Bool,
    canReleaseClaims: Bool,
    settling: Set<UUID>
  ) -> Bool {
    var observed = trainingObservations[planID] ?? []
    var overflowed = trainingObservationOverflows.contains(planID)
    for key in keys where !observed.contains(key) {
      guard observed.count < RetentionLimits.trainingObservations else {
        overflowed = true
        break
      }
      observed.insert(key)
    }
    guard sweepComplete else {
      trainingObservations[planID] = observed
      if overflowed { trainingObservationOverflows.insert(planID) }
      return overflowed
    }
    if canReleaseClaims && !overflowed {
      releaseTrainingClaims(of: planID, keeping: observed, settling: settling)
    }
    trainingObservations[planID] = []
    trainingObservationOverflows.remove(planID)
    return overflowed
  }

  /// Releases the plan's claims that `observed` lacks, except those whose correction may still act or may have acted unconfirmed.
  private mutating func releaseTrainingClaims(
    of planID: String,
    keeping observed: Set<String>,
    settling: Set<UUID>
  ) {
    let held = settling.union(records.filter(\.holdsTrainingClaim).map(\.id))
    trainingClaims = trainingClaims.filter { key, recordID in
      !key.hasPrefix(planID + ":") || observed.contains(key) || held.contains(recordID)
    }
  }

  /// Removes the claims and observations of a training plan.
  mutating func forgetTraining(of planID: String) {
    trainingClaims = trainingClaims.filter { !$0.key.hasPrefix(planID + ":") }
    trainingObservations[planID] = nil
    trainingObservationOverflows.remove(planID)
  }
}

extension DecisionRecord {
  /// Whether this correction awaits dispatch, or may have sent a move whose result is unknown.
  fileprivate var holdsTrainingClaim: Bool {
    outcome == .pending || (decision.action != .none && mayHaveSentUnconfirmedAction)
  }

  private var mayHaveSentUnconfirmedAction: Bool {
    outcome == .requested || (outcome == .failed && !actionNeverSent)
  }
}
