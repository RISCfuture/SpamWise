public import Foundation

extension Pipeline {
  private static let correctionSlices = StateSlices(
    CorrectionUndo.slices.parts.union([.training, .contacts, .goodCandidates]),
    reviewedLabels: CorrectionUndo.slices.reviewedLabels
  )
  /// The principal action recorded for a correction to `label`.
  static func correctionAction(_ label: MailLabel) -> MailAction {
    label == .inbox ? .moveToInbox : .moveToJunk
  }
  /**
   The ordered mail steps that leave a corrected message in the state its new label defines.

   Good and Junk corrections of a message SpamWise annotated for Review remove that `annotation`.
   */
  static func correctionSteps(_ label: MailLabel, annotation: MailAction?) -> [MailAction] {
    let clearing = [annotation?.clearingAnnotation].compactMap(\.self)
    return label == .inbox ? [.moveToInbox] + clearing : clearing + [.moveToJunk]
  }
  static func collectsLearning(_ options: AdvancedSettings) -> Bool {
    options.fingerprints || options.bayes || options.learnedWeights
  }
  /**
   Atomically saves a correction's rule, example, reviewed label and learning, then attempts
   its separately recorded mail steps.

   Message text is read before saving, for the example's excerpt and, when a setting keeps
   them, the reviewed label's content and learning; when it is unavailable the correction is
   saved without it. Once the correction is saved, every problem with its mail steps, including
   a claim that cannot be recorded, is reported through the returned record's outcome.

   - Parameters:
     - recordID: The Activity record being corrected.
     - intent: What the user wants to happen to the message and its sender.
     - scope: Whether a saved rule covers the sender's address or its whole domain; only
       ``CorrectionIntent/good`` and ``CorrectionIntent/unwantedSender`` accept a domain.
     - adapter: The integration that reads the message and performs the mail steps.
     - trainingPlanID: The training folder whose placement this correction claims, if any.

   - Throws: ``CorrectionError`` when the record or its sender cannot be corrected, or a
     storage error when the correction cannot be saved; nothing is saved either way.
   */
  public func correct(
    recordID: UUID,
    intent: CorrectionIntent,
    scope: RuleScope = .address,
    adapter: (any MailClientAdapter)? = nil,
    trainingPlanID: String? = nil
  ) async throws -> DecisionRecord {
    try await correct(
      intent.request(recordID: recordID, scope: scope, trainingPlanID: trainingPlanID),
      adapter: adapter,
      message: nil
    )
  }
  /**
   Records that the user resolved an orange Review flag SpamWise set, by clearing it on a message
   that stayed in the Inbox or by deleting the message: a Good correction that saves no sender
   rule and requests no mail step.

   - Parameters:
     - resolution: How the user resolved the flag.
     - recordID: The Activity record of the flagged message.
     - adapter: The client the message is read through when `message` is nil.
     - message: The message already read, such as its copy in Trash.
   */
  func recordResolvedReview(
    _ resolution: ReviewResolution,
    recordID: UUID,
    adapter: (any MailClientAdapter)?,
    message: ParsedMessage?
  ) async throws -> DecisionRecord {
    var request = CorrectionIntent.good.request(recordID: recordID, searchesAccount: false)
    request.resolvedReview = resolution
    return try await correct(request, adapter: adapter, message: message)
  }
  /// Corrects a record, reading its message through `adapter` when `message` is nil.
  func correct(
    _ request: CorrectionRequest,
    adapter: (any MailClientAdapter)?,
    message: ParsedMessage?
  ) async throws -> DecisionRecord {
    guard request.allowsScope else { throw CorrectionError.domainScopeUnsupported }
    let reviewed = await reviewedMessage(
      recordID: request.recordID,
      known: message,
      adapter: adapter
    )
    let correction = try await StateRepository.transaction(store) { transaction in
      try transaction.load(
        StateSlices(
          Self.correctionSlices.parts,
          records: .only([request.recordID]),
          reviewedLabels: Self.correctionSlices.reviewedLabels
        )
      )
      let correction = try transaction.state.applyCorrection(request, message: reviewed)
      try transaction.commit()
      request.batch?.recordSaved()
      return correction
    }
    do {
      return try await dispatch(
        correction.record,
        adapter: adapter,
        forceDryRun: false,
        mode: .correction(steps: correction.steps, searchesAccount: request.searchesAccount)
      )
    } catch {
      return await recordUnstarted(correction.record, cause: error)
    }
  }
  /**
   The whole-sender rule that still decides mail from a corrected sender against the correction's intent.

   A Review correction leaves a matching domain rule in force; the caller can warn about it. An
   Allow rule is not reported after a correction that depends on the sender's authentication
   when the sender is unverified, because such a rule cannot decide that mail.
   */
  public func overridingRule(for correction: DecisionRecord) async throws -> SenderRule? {
    guard let sender = correction.sender, let stance = correction.correctionStance else {
      return nil
    }
    let rules = try await StateRepository.load(store, StateSlices([.rules])).rules
    return AppState.decisiveRule(for: sender, in: rules).flatMap { rule in
      stance.conflicts(with: rule, evidence: correction.evidence) ? rule : nil
    }
  }
  /// Records that a saved correction's mail steps never started, so its outcome does not stay pending.
  func recordUnstarted(_ correction: DecisionRecord, cause: any Error) async
    -> DecisionRecord
  {
    var record = correction
    record.outcome = .failed
    record.actionNeverSent = true
    record.actionError = Self.notAttemptedDescription(cause)
    try? await saveObservedOutcome(record)
    return record
  }
  /// Bounded message text for the example's excerpt, reviewed label and learning, or nil when unavailable.
  private func reviewedMessage(
    recordID: UUID,
    known: ParsedMessage?,
    adapter: (any MailClientAdapter)?
  ) async -> ParsedMessage? {
    if let known { return known.boundedForRetention() }
    guard
      let state = try? await StateRepository.load(store, StateSlices(records: .only([recordID])))
    else { return nil }
    guard let identity = state.records.first(where: { $0.id == recordID })?.identity,
      let envelope = try? await adapter?.lookup(identity)
    else { return nil }
    return try? MIMEParser().parse(envelope.raw).boundedForRetention()
  }
}

/// How the user resolved an orange Review flag SpamWise set.
enum ReviewResolution: Sendable {
  /// The user cleared the flag and left the message in the Inbox.
  case flagCleared
  /// The user deleted the message, which SpamWise found in the account's Trash.
  case messageDeleted

  /// The reason the correction records.
  var reason: DecisionReason {
    switch self {
      case .flagCleared: .reviewFlagCleared
      case .messageDeleted: .reviewMessageDeleted
    }
  }
}

/// One correction a user requested.
struct CorrectionRequest: Sendable {
  /// The Activity record being corrected.
  var recordID: UUID
  /// What the user wants to happen.
  var intent: CorrectionIntent
  /// Whether a saved rule covers the sender's address or its whole domain.
  var scope: RuleScope = .address
  /// The training folder whose placement this correction claims, if any.
  var trainingPlanID: String?
  /// The account the message was first received in, when it was placed in another account's training folder.
  var originAccountID: String?
  /// How the user resolved SpamWise's orange Review flag, when the correction records that: it
  /// saves no sender rule, gives its own reason, takes no mail step, and leaves the user's latest
  /// correction undo and the policy revision as they are.
  var resolvedReview: ReviewResolution?
  /// The category the user gave the message, replacing the model's unless the intent gives one.
  var category: MailCategory?
  /// The record of an explicitly selected message, saved with the correction that corrects it.
  var seed: DecisionRecord?
  /// The Review annotation SpamWise left on the message, when the corrected record doesn't carry it.
  var reviewAnnotation: MailAction?
  /// Whether the mail steps may find the message outside its recorded mailbox; false leaves a
  /// message that has since left it untouched.
  var searchesAccount = true
  /// The selected-message batch whose undo reverts this correction with the others.
  var batch: CorrectionBatch?

  /// The label the message takes.
  var label: MailLabel { intent.label }
  /// Whether the scope is one the request's intent supports.
  var allowsScope: Bool { scope == .address || intent.allowsDomainScope }
}

extension CorrectionIntent {
  /// A request to apply this intent to a record.
  func request(
    recordID: UUID,
    scope: RuleScope = .address,
    trainingPlanID: String? = nil,
    searchesAccount: Bool = true
  ) -> CorrectionRequest {
    var request = CorrectionRequest(
      recordID: recordID,
      intent: self,
      scope: scope,
      trainingPlanID: trainingPlanID
    )
    request.searchesAccount = searchesAccount
    return request
  }
}

/// What a saved correction asked for, as far as a conflicting rule is concerned.
private enum CorrectionStance {
  case intent(CorrectionIntent)

  /// Whether `rule` would still decide the corrected sender's mail against this stance.
  func conflicts(with rule: SenderRule, evidence: EvidenceBundle?) -> Bool {
    switch (self, rule.disposition) {
      case (.intent(.good), .block), (.intent(.unwantedSender), .allow): true
      case (.intent(.good), .allow), (.intent(.unwantedSender), .block): false
      case (.intent(.spam), .allow), (.intent(.phishing), .allow):
        evidence?.senderAuthentication == .alignedPass
      case (.intent(.unwantedMarketing), _), (.intent(.spam), .block), (.intent(.phishing), .block):
        false
    }
  }
}

extension DecisionRecord {
  fileprivate var correctionStance: CorrectionStance? {
    if case .userCorrection(_, let intent?) = decision.reason { return .intent(intent) }
    switch correctedLabel {
      case .inbox: return .intent(.good)
      case .junk: return .intent(.unwantedSender)
      case .review, nil: return nil
    }
  }
}

extension DecisionRecord {
  /// The Review annotation SpamWise applied or requested for this message, if any.
  var reviewAnnotation: MailAction? {
    guard decision.action.clearingAnnotation != nil, [.applied, .requested].contains(outcome)
    else { return nil }
    return decision.action
  }
}

extension SenderRule {
  fileprivate func matches(address: String, domain: String?) -> Bool {
    (scope == .address && value == address) || (scope == .domain && value == domain)
  }
}

extension AppState {
  /// The sender rule ``Gates`` applies first for `sender`: its address rule, else its domain rule.
  static func decisiveRule(for sender: String, in rules: [SenderRule]) -> SenderRule? {
    let address = sender.lowercased()
    let domain = DomainResolver().domain(ofAddress: address)
    return [(RuleScope.address, address), (.domain, domain)].lazy.compactMap { scope, value in
      rules.filter { $0.scope == scope && $0.value == value }.max { $0.updatedAt < $1.updatedAt }
    }.first
  }
  fileprivate mutating func applyCorrection(
    _ request: CorrectionRequest,
    message: ParsedMessage?
  ) throws -> (record: DecisionRecord, steps: [MailAction]) {
    let label = request.label, scope = request.scope
    if let seed = request.seed { record(seed) }
    guard let index = records.firstIndex(where: { $0.id == request.recordID }) else {
      throw CorrectionError.recordNotFound
    }
    let previous = records[index], before = self
    let trainingKey = try TrainingFolders.claimKey(
      planID: request.trainingPlanID,
      intent: request.intent,
      identity: previous.identity,
      state: self
    )
    guard let address = previous.sender.flatMap(MIMEParser.address) else {
      throw CorrectionError.unreadableSender
    }
    let domain = DomainResolver().domain(ofAddress: address)
    let senderCategories = SenderCategoryRule.categories(for: address, in: senderCategoryRules)
    try applyCorrectionRule(
      request,
      address: address,
      domain: domain,
      authentication: previous.evidence?.senderAuthentication,
      senderCategories: senderCategories,
      category: request.category ?? previous.verdict?.category
    )
    let linkedSampleID =
      reviewedLabels.first { $0.id == previous.identity.contentHash }?.sampleID
      ?? previous.identity.contentHash
    let sampleID = previous.sampleID ?? message.map(LearningSample.identity) ?? linkedSampleID
    var example = CorrectionExample(
      sender: address,
      domain: domain,
      subject: previous.subject ?? "",
      excerpt: "",
      label: label,
      promptScope: !request.intent.quotesExample
        ? nil
        : (request.originAccountID ?? previous.identity.accountID)
          .map(CorrectionExample.PromptScope.account)
    )
    example.sampleID = sampleID
    example.intent = request.intent
    example.category =
      request.intent.exampleCategory ?? request.category ?? previous.verdict?.category
    if request.intent == .good, let category = example.category,
      senderCategories.contains(category)
    {
      example.category = nil
    }
    corrections.append(example)
    corrections = Array(corrections.suffix(RetentionLimits.corrections))
    let change = AuditEvent.Change.corrected(
      scope: scope,
      sender: address,
      label: label,
      intent: request.intent
    )
    if request.resolvedReview != nil {
      audit(change)
      preservesCorrectionUndo = true
    } else {
      invalidatePendingWork(change)
    }
    records[index].correctedLabel = label
    var correction = DecisionRecord(
      identity: previous.identity,
      sender: address,
      subject: previous.subject,
      evidence: previous.evidence,
      decision: .init(
        label: label,
        action: request.resolvedReview != nil
          ? .none : Pipeline.correctionAction(label),
        reason: request.resolvedReview?.reason
          ?? .userCorrection(scope: scope, intent: request.intent)
      ),
      outcome: .pending,
      path: .correction,
      revision: revision
    )
    correction.correctedLabel = label
    correction.sampleID = sampleID
    correction.originAccountID = request.originAccountID
    if request.resolvedReview == nil {
      correctionUndo = CorrectionUndo(
        state: before,
        source: previous,
        recordID: correction.id,
        revision: revision,
        batch: request.batch
      )
    }
    record(correction)
    recordLabel(request, for: correction, linkedSampleID: linkedSampleID, message: message)
    if let trainingKey { trainingClaims[trainingKey] = correction.id }
    return (
      correction,
      request.resolvedReview != nil
        ? []
        : Pipeline.correctionSteps(
          label,
          annotation: request.reviewAnnotation ?? previous.reviewAnnotation
        )
    )
  }
  /**
   Saves the rules a correction implies.

   Good saves an Allow and Unwanted Sender a Block, and a domain rule replaces the sender's
   contradicting address rule, which would otherwise take precedence. Good for a sender with a
   category rule saves no Allow, which would also free the kinds of mail the rule junks; it
   only removes the address Block. An Allow for a whole domain and a Block of a sender each
   remove the category rule at that scope. Spam saves an address Block only for a sender whose
   authentication is trusted and aligned, and Phishing saves none. Unwanted Marketing adds the
   message's category to the sender's category rule and, for an authenticated sender, removes
   the whole-sender rules that would decide the sender's mail before classification. No intent
   saves a rule for one of the user's own addresses. Review removes the sender's address rule
   and saves no new one.
   */
  private mutating func applyCorrectionRule(
    _ request: CorrectionRequest,
    address: String,
    domain: String?,
    authentication: SenderAuthentication?,
    senderCategories: Set<MailCategory>,
    category: MailCategory?
  ) throws {
    let intent = request.intent
    guard !isOwnAddress(address), request.resolvedReview == nil else { return }
    switch intent {
      case .unwantedMarketing:
        saveCategoryRule(category, scopedTo: address, domain: domain)
        if authentication == .alignedPass {
          rules.removeAll { $0.matches(address: address, domain: domain) }
        }
      case .good where request.scope == .address && !senderCategories.isEmpty:
        rules.removeAll {
          $0.scope == .address && $0.value == address && $0.disposition == .block
        }
      case .good, .unwantedSender, .spam, .phishing:
        try saveWholeSenderRule(for: request, address: address, domain: domain, authentication)
    }
  }
  private mutating func saveWholeSenderRule(
    for request: CorrectionRequest,
    address: String,
    domain: String?,
    _ authentication: SenderAuthentication?
  ) throws {
    let intent = request.intent
    guard let disposition = intent.ruleDisposition(authentication) else { return }
    let value: String
    switch request.scope {
      case .address: value = address
      case .domain:
        guard let domain else { throw CorrectionError.noRegistrableDomain(sender: address) }
        value = domain
    }
    let rule = SenderRule(scope: request.scope, value: value, disposition: disposition)
    rules = Gates.replacing(rule, in: rules)
    if request.scope == .domain {
      rules.removeAll {
        $0.scope == .address && $0.value == address && $0.disposition != rule.disposition
      }
    }
    if intent == .unwantedSender || request.scope == .domain {
      senderCategoryRules.removeAll { $0.scope == rule.scope && $0.value == rule.value }
    }
  }
  /// Adds the message's graymail category, or Promotions, to the category rule for its sender's domain, or for its address at a shared mailbox provider.
  private mutating func saveCategoryRule(
    _ messageCategory: MailCategory?,
    scopedTo address: String,
    domain: String?
  ) {
    let category = messageCategory.flatMap { $0.isGraymail ? $0 : nil } ?? .promotion
    let (scope, value) =
      domain.flatMap { SharedMailboxDomains.contains($0) ? nil : (RuleScope.domain, $0) }
      ?? (.address, address)
    var rule =
      senderCategoryRules.first { $0.scope == scope && $0.value == value }
      ?? SenderCategoryRule(scope: scope, value: value, categories: [])
    rule.categories.insert(category)
    rule.updatedAt = .now
    senderCategoryRules.removeAll { $0.id == rule.id }
    senderCategoryRules.append(rule)
    senderCategoryRules = Array(
      senderCategoryRules.sorted { $0.updatedAt < $1.updatedAt }.suffix(RetentionLimits.senderRules)
    )
  }
  private func isOwnAddress(_ address: String) -> Bool {
    ownAddresses.contains { $0.caseInsensitiveCompare(address) == .orderedSame }
  }
  /// Records the correction's reviewed label under the record's sample identity, and its learning unless the intent keeps it out of statistics.
  private mutating func recordLabel(
    _ request: CorrectionRequest,
    for record: DecisionRecord,
    linkedSampleID: String,
    message: ParsedMessage?
  ) {
    let label = request.label
    let sampleID = record.sampleID ?? linkedSampleID
    goodCandidates.discard(identityKey: record.identity.key, sampleID: sampleID)
    for index in corrections.indices
    where [linkedSampleID, sampleID].contains(corrections[index].sampleID) {
      corrections[index].sampleID = sampleID
      if let message { corrections[index].quote(message.text) }
    }
    let reviewed = ReviewedLabel(
      identity: record.identity,
      label: label,
      message: settings.advancedOptions.retainReviewedContent ? message : nil,
      sampleID: sampleID,
      intent: request.intent,
      threat: request.intent.threat
    )
    if correctionUndo?.recordID == record.id { correctionUndo?.confirmed = true }
    let inserted = insertReviewedLabel(reviewed)
    guard request.intent.trainsStatistics else {
      learning.forget(sampleID: sampleID)
      return
    }
    guard inserted else { return }
    if Pipeline.collectsLearning(settings.advancedOptions), let message {
      learning.recordCorrection(
        message: message,
        evidence: record.evidence ?? EvidenceBundle(message: message),
        label: label,
        sampleID: sampleID
      )
    }
  }
}

extension CorrectionIntent {
  /// The rule a correction to this intent saves for a sender with `authentication`, if any.
  fileprivate func ruleDisposition(_ authentication: SenderAuthentication?) -> RuleDisposition? {
    switch self {
      case .good: .allow
      case .unwantedSender: .block
      case .spam: authentication == .alignedPass ? .block : nil
      case .unwantedMarketing, .phishing: nil
    }
  }
}
