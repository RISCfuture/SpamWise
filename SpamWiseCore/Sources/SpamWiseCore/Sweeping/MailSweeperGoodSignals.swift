import SwiftData
public import Foundation

/// When each account's Inbox marks were last read for each kind of good signal.
private struct GoodSignalCadence: Codable, Sendable {
  var last: [String: Date] = [:]
}

extension MailSweeper {
  private static let cadenceKey = "good-signals-v1"
  /// Shortest time between reads of an account's orange flags.
  public static let flagCheckInterval: TimeInterval = 3600
  /// Shortest time between reads of an account's read mail.
  public static let readCheckInterval: TimeInterval = 86_400
  private static let flagLookbackSec = 15.0 * 86_400
  private static let keptAfterSec = 14.0 * 86_400
  private static let keptWindowSec = 86_400.0
  private static let maximumKeptSpanSec = 3.0 * 86_400
  private static let inboxStateLimit = 1000
  private static let maximumFlagCandidates = 200
  private static let maximumTrashLookups = 20

  /**
   Learns from how the user treats mail SpamWise left in the Inbox, once an account's cadence
   allows: a cleared Review flag, or a flagged message deleted to Trash, is a Good correction, and
   mail read and kept for 14 days becomes a weak Good sample.

   Each read costs one Mail handler call per account, and none for an account with nothing to
   compare. A failure in one account never stops the others.
   */
  func observeGoodSignals(in accounts: [MailAccount]) async {
    for account in accounts {
      guard !Task.isCancelled, (try? await currentSettings().paused) == false else { return }
      await observe(.flags, of: account) { try await resolvedReviewFlags(in: account) }
      await observe(.reads, of: account) { try await readAndKept(in: account) }
    }
  }

  /// Runs `pass` when `signal` is due for `account`, stamping the attempt first so a failing pass doesn't repeat every sweep.
  private func observe(
    _ signal: Signal,
    of account: MailAccount,
    _ pass: () async throws -> Void
  ) async {
    let key = signal.rawValue + ":" + account.id, current = now()
    let due = try? await store.update(Self.cadenceKey, default: GoodSignalCadence()) { cadence in
      guard current.timeIntervalSince(cadence.last[key] ?? .distantPast) >= signal.interval else {
        return false
      }
      cadence.last[key] = current
      return true
    }
    guard due == true else { return }
    try? await pass()
  }

  /**
   Records a Good correction for each Review flag SpamWise set that the user cleared while the
   message stayed in the Inbox, or whose message the user deleted to the account's Trash.

   Trash is searched only for flagged messages absent from a complete read of the Inbox, a bounded
   number of them per pass, newest first.
   */
  private func resolvedReviewFlags(in account: MailAccount) async throws {
    let since = now().addingTimeInterval(-Self.flagLookbackSec)
    let candidates = try await StateRepository.reviewFlagCandidates(
      store,
      accountID: account.id,
      since: since,
      limit: Self.maximumFlagCandidates
    )
    guard !candidates.isEmpty,
      let states = try await source.inboxStates(
        accountID: account.id,
        receivedSince: since,
        receivedBefore: nil
      )
    else { return }
    let unflagged = Set(
      states.uniquelyIdentified.filter { $0.flagIndex == InboxMessageState.noFlagIndex }
        .map(\.messageID)
    )
    let inInbox = Set(states.map(\.messageID))
    let readsWholeInbox = states.count < Self.inboxStateLimit
    var trashLookups = 0
    for record in candidates {
      try Task.checkCancellation()
      guard let messageID = record.identity.messageID.map(GoodCandidate.normalized),
        try await source.recordsOrangeFlag(on: record.identity)
      else { continue }
      if unflagged.contains(messageID) {
        guard try await isStillInInbox(record.identity) else { continue }
        await resolve(record, as: .flagCleared, message: nil)
      } else if readsWholeInbox, !inInbox.contains(messageID),
        trashLookups < Self.maximumTrashLookups
      {
        trashLookups += 1
        guard let message = await trashedMessage(record.identity) else { continue }
        await resolve(record, as: .messageDeleted, message: message)
      }
    }
  }

  /// Records the user's resolution of a Review flag, then forgets the flag once it is recorded.
  private func resolve(
    _ record: DecisionRecord,
    as resolution: ReviewResolution,
    message: ParsedMessage?
  ) async {
    guard
      (try? await pipeline.recordResolvedReview(
        resolution,
        recordID: record.id,
        adapter: source,
        message: message
      )) != nil
    else { return }
    await source.forgetOrangeFlag(on: record.identity)
  }

  /// The message's copy in its account's Trash, parsed; nil when it isn't there or can't be read.
  private func trashedMessage(_ identity: MessageIdentity) async -> ParsedMessage? {
    guard let envelope = try? await source.trashedCopy(of: identity) else { return nil }
    return try? MIMEParser().parse(envelope.raw)
  }

  /// Whether the message the record names is still where SpamWise found it, in its Inbox, rather than another message that reuses its Message-ID.
  private func isStillInInbox(_ identity: MessageIdentity) async throws -> Bool {
    guard let found = try await source.lookup(identity)?.identity else { return false }
    return found.mailbox == identity.mailbox && found.localID == identity.localID
      && found.contentHash == identity.contentHash
  }

  /**
   Promotes candidates whose messages are still in the Inbox, read, once 14 days have passed
   since they arrived, to weak Good samples.

   Each pass reads the received-date window from where the previous one ended to 14 days ago, at
   most three days of it, so no message slips between passes however late its candidate was
   remembered. A window that fills Mail's row limit doesn't advance, so the next pass reads it again.
   */
  private func readAndKept(in account: MailAccount) async throws {
    let cutoff = now().addingTimeInterval(-Self.keptAfterSec)
    let candidates = try await StateRepository.goodCandidates(store, accountID: account.id)
      .filter { $0.received <= cutoff }
    guard !candidates.isEmpty else { return }
    let watermarkKey = "readbefore:" + account.id
    let watermark = try await store.read(Self.cadenceKey, default: GoodSignalCadence())
      .last[watermarkKey]
    let since = max(
      watermark ?? cutoff.addingTimeInterval(-Self.keptWindowSec),
      cutoff.addingTimeInterval(-Self.maximumKeptSpanSec)
    )
    guard since < cutoff,
      let states = try await source.inboxStates(
        accountID: account.id,
        receivedSince: since,
        receivedBefore: cutoff
      )
    else { return }
    let kept = Set(states.uniquelyIdentified.filter(\.isRead).map(\.messageID))
    let promotions = Set(candidates.map(\.messageID)).intersection(kept)
    if !promotions.isEmpty {
      _ = try await StateRepository.update(
        store,
        loading: StateSlices([.learning, .goodCandidates])
      ) { state in
        state.promoteGoodCandidates {
          $0.accountID == account.id && $0.received <= cutoff && promotions.contains($0.messageID)
        }
      }
    }
    guard states.count < Self.inboxStateLimit else { return }
    try await store.update(Self.cadenceKey, default: GoodSignalCadence()) {
      $0.last[watermarkKey] = cutoff
    }
  }

  private enum Signal: String {
    case flags, reads

    var interval: TimeInterval {
      switch self {
        case .flags: MailSweeper.flagCheckInterval
        case .reads: MailSweeper.readCheckInterval
      }
    }
  }
}

extension [InboxMessageState] {
  /// The states whose Message-ID no other state carries; a Message-ID that appears twice, or
  /// that a second message reuses, identifies no message.
  fileprivate var uniquelyIdentified: [InboxMessageState] {
    let counts = Dictionary(grouping: self, by: \.messageID).mapValues(\.count)
    return filter { counts[$0.messageID] == 1 }
  }
}

extension StateRepository {
  /// The settled orange-flag Review decisions of `accountID` since `since` that are still uncorrected, newest first.
  static func reviewFlagCandidates(
    _ store: Store,
    accountID: String,
    since: Date,
    limit: Int
  ) async throws -> [DecisionRecord] {
    try await transaction(store) { transaction in
      let ids = try transaction.reviewDecisionIDs(accountID: accountID, since: since, limit: limit)
      try transaction.load(StateSlices(records: .only(ids)))
      return transaction.state.records.filter {
        $0.decision.action == .orangeFlag && $0.outcome == .applied && $0.actionSettled
          && $0.correctedLabel == nil && !$0.correctionUndone
          && $0.identity.accountID == accountID
      }.sorted { $0.date > $1.date }
    }
  }

  /// The weak Good candidates of `accountID`.
  static func goodCandidates(_ store: Store, accountID: String) async throws -> [GoodCandidate] {
    try await load(store, StateSlices([.goodCandidates])).goodCandidates.entries.filter {
      $0.accountID == accountID
    }
  }
}

extension StateTransaction {
  /// Identifiers of uncorrected Review decisions of `accountID` since `since`, newest first, without decoding them.
  fileprivate func reviewDecisionIDs(accountID: String, since: Date, limit: Int) throws
    -> Set<UUID>
  {
    let applied = ActionOutcome.applied.rawValue, review = MailLabel.review.rawValue
    let account: String? = accountID
    var descriptor = FetchDescriptor<RecordRow>(
      predicate: #Predicate {
        $0.accountID == account && $0.outcome == applied && $0.label == review
          && $0.correctedLabel == nil && $0.date >= since
      },
      sortBy: [SortDescriptor(\.date, order: .reverse)]
    )
    descriptor.fetchLimit = limit
    return Set(try context.fetch(descriptor).compactMap { UUID(uuidString: $0.key) })
  }
}
