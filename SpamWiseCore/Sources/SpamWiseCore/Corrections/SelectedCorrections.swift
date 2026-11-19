import Foundation
import Synchronization

/**
 Selected-message corrections requested together, which one undo reverts as a unit.

 Pass the same batch to each of its corrections. Its undo restores the rules and learning from
 before the first of them, or, when another change was saved in between, from after that change.
 */
public final class CorrectionBatch: Sendable {
  /// Identifies the batch's corrections in their undo.
  let id = UUID()
  private let saved = Mutex(0)

  /// How many of the batch's corrections have been saved.
  var savedCount: Int { saved.withLock { $0 } }

  /// Creates a batch with no saved corrections.
  public init() {}

  /// Counts a correction of the batch once it is saved.
  func recordSaved() { saved.withLock { $0 += 1 } }
}

extension Pipeline {
  /**
   Corrects an explicitly selected message without first invoking a classifier.

   The message's record is saved with the correction, so a correction that fails leaves no
   record. A Review annotation that SpamWise left on the message is removed like one on a
   corrected Activity record, and the category of the record that claimed the message's action
   becomes the example's category. Corrections given the same `batch` are undone together.
   */
  public func correct(
    envelope: MailEnvelope,
    intent: CorrectionIntent,
    scope: RuleScope = .address,
    adapter: (any MailClientAdapter)? = nil,
    trainingPlanID: String? = nil,
    batch: CorrectionBatch? = nil
  ) async throws -> DecisionRecord {
    try await correct(
      envelope: envelope,
      requesting: intent,
      scope: scope,
      adapter: adapter,
      trainingPlanID: trainingPlanID,
      batch: batch
    )
  }

  private func correct(
    envelope: MailEnvelope,
    requesting intent: CorrectionIntent,
    scope: RuleScope,
    adapter: (any MailClientAdapter)?,
    trainingPlanID: String?,
    batch: CorrectionBatch?
  ) async throws -> DecisionRecord {
    let message = try MIMEParser().parse(envelope.raw)
    let sweptAccounts =
      trainingPlanID == nil
      ? [] : try await MailHealthRepository.load(store).keys.filter { !$0.hasPrefix("folder:") }
    let selection = try await StateRepository.transaction(store) { transaction in
      try transaction.loadClaim(for: envelope.identity)
      let origin =
        trainingPlanID == nil
        ? nil : try transaction.originAccount(of: envelope.identity, among: sweptAccounts)
      let decided = try transaction.decidingRecord(of: envelope.identity, in: origin)
      let state = transaction.state
      var seed = DecisionRecord(
        identity: envelope.identity,
        sender: message.fromAddress,
        subject: message.subject,
        evidence: EvidenceBundle(
          message: message,
          trustedAuthServers: state.settings.mailOptions.trustedAuthServers(
            for: envelope.identity.accountID
          )
        ),
        decision: .init(label: nil, action: .none, reason: .selectedForCorrection),
        outcome: .noAction,
        path: .selection,
        revision: state.revision
      )
      seed.sampleID = LearningSample.identity(for: message)
      return (
        seed: seed, annotation: decided?.reviewAnnotation, category: decided?.verdict?.category,
        origin: origin
      )
    }
    var request = CorrectionRequest(
      recordID: selection.seed.id,
      intent: intent,
      scope: scope,
      trainingPlanID: trainingPlanID
    )
    request.seed = selection.seed
    request.reviewAnnotation = selection.annotation
    request.category = selection.category
    request.originAccountID = selection.origin
    request.batch = batch
    return try await correct(request, adapter: adapter, message: message)
  }
}

extension StateTransaction {
  /**
   The record that holds the action claim of the message `identity` names, or, for a copy
   that now lives in another account, of the original in `origin`: the claim holder, else the
   newest record that carries a verdict, because a dry run claims nothing.
   */
  fileprivate func decidingRecord(of identity: MessageIdentity, in origin: String?) throws
    -> DecisionRecord?
  {
    guard let origin else {
      return state.claimedActions[identity.key].flatMap { id in
        state.records.first { $0.id == id }
      }
    }
    var original = identity
    original.accountID = origin
    try loadClaim(for: original)
    try load(StateSlices(records: .only(recordIDs(identityKey: original.key))))
    if let claimed = state.claimedActions[original.key].flatMap({ id in
      state.records.first { $0.id == id }
    }) {
      return claimed
    }
    return state.records.filter { $0.identity.key == original.key && $0.verdict != nil }
      .max { $0.date < $1.date }
  }

  /**
   The other account whose records already hold this message, if any.

   A message placed in another account's training folder is a copy that now lives there;
   its content and Message-ID identify it in the account it came from.
   */
  fileprivate func originAccount(of identity: MessageIdentity, among sweptAccounts: [String]) throws
    -> String?
  {
    let mailOptions = state.settings.mailOptions
    let candidates = Set(state.settings.validatedAccounts)
      .union(mailOptions.accountIDs ?? []).union(mailOptions.trainingFolders.keys)
      .union(sweptAccounts)
      .subtracting([identity.accountID ?? ""]).sorted()
    return try candidates.first { accountID in
      var other = identity
      other.accountID = accountID
      return try !recordIDs(identityKey: other.key).isEmpty
    }
  }
}
