import Foundation
import Testing
import SpamWiseCore

@Suite
struct `Correction of a message whose classification failed` {
  private let store: Store
  private let adapter = RecordingAdapter()
  private let pipeline: Pipeline
  /// The unclassified record, which also queued a retry.
  private let failed: DecisionRecord

  init() async throws {
    store = try testStore()
    pipeline = Pipeline(
      store: store,
      classifier: MockClassifier(operation: { _ in throw ClassificationError.rateLimited })
    )
    failed = await pipeline.process(try envelope(), adapter: adapter)
  }

  private func state() async throws -> AppState { try await StateRepository.load(store) }

  @discardableResult
  private func correct(_ label: MailLabel) async throws -> DecisionRecord {
    try await pipeline.correct(recordID: failed.id, label: label, adapter: adapter)
  }

  @discardableResult
  private func correct(_ intent: CorrectionIntent) async throws -> DecisionRecord {
    try await pipeline.correct(recordID: failed.id, intent: intent, adapter: adapter)
  }

  /// Corrects the failed record as Junk, running `interruption` once between saving the
  /// correction and claiming its mail steps.
  private func correctJunk(interruptedBy interruption: @escaping @Sendable () async throws -> Void)
    async throws -> DecisionRecord
  {
    let checks = Counter()
    await adapter.beforeEachSupportCheck {
      checks.increment()
      if checks.value == 1 { try? await interruption() }
    }
    return try await correct(.junk)
  }

  private func edit(_ body: @escaping @Sendable (inout AdvancedSettings) -> Void) async throws {
    try await StateRepository.editSettings(store) { body(&$0.advancedOptions) }
  }

  private func reviewedLabelID() async throws -> String {
    try #require(await state().reviewedLabels.first?.id)
  }

  @Test(arguments: [false, true])
  func `keeps a pending retry unchanged during previews`(previewSucceeds: Bool) async throws {
    let pending = try #require(await state().retries.first)
    let preview =
      previewSucceeds
      ? Pipeline(
        store: store,
        classifier: MockClassifier(verdict: .init(label: .junk, confidence: 99, reason: "preview"))
      ) : pipeline
    _ = await preview.process(try envelope(), adapter: adapter, forceDryRun: true)
    #expect(try await state().retries == [pending])
  }

  @Test(arguments: [false, true])
  func `keeps a correction in force when other mail or the policy changes before it claims`(
    editsPolicy: Bool
  ) async throws {
    let other = try envelope("authentic-contact")
    let pipeline = pipeline, adapter = adapter, store = store
    let correction = try await correctJunk {
      if editsPolicy {
        try await StateRepository.editSettings(store) { $0.strength = .aggressive }
      } else {
        _ = try await pipeline.correct(envelope: other, label: .inbox, adapter: adapter)
      }
    }
    #expect(correction.outcome == .dryRun)
    let current = try await state()
    #expect(current.records.count(where: { $0.path == .correction }) == (editsPolicy ? 1 : 2))
    #expect(current.revision == correction.revision + 1)
  }

  @Test
  func `lets a newer correction of the same message replace an older one`() async throws {
    let pipeline = pipeline, adapter = adapter, failed = failed
    let older = try await correctJunk {
      _ = try await pipeline.correct(recordID: failed.id, label: .inbox, adapter: adapter)
    }
    #expect(older.outcome == .superseded)
    let newer = try #require(
      await state().records.first { $0.path == .correction && $0.correctedLabel == .inbox }
    )
    #expect(newer.outcome == .dryRun)
  }

  @Test
  func `discards pending retries and saves an account-scoped address rule`() async throws {
    try await correct(.inbox)
    let corrected = try await state()
    #expect(corrected.retries.isEmpty)
    #expect(corrected.rules.map(\.scope) == [.address])
    #expect(corrected.corrections.map(\.promptScope) == [.account("account-A")])
    #expect(await adapter.actions.isEmpty)
  }

  @Test
  func `records a Review correction with an excerpt but no rule, content or learning`()
    async throws
  {
    await adapter.retain(try envelope())
    let review = try await correct(.review)
    let reviewed = try await state()
    #expect(review.decision.action == .orangeFlag)
    #expect(reviewed.rules.isEmpty)
    #expect(reviewed.reviewedLabels.map(\.label) == [.review])
    #expect(reviewed.reviewedLabels.allSatisfy { $0.message == nil })
    #expect(reviewed.corrections.last?.label == .review)
    #expect(reviewed.corrections.last?.excerpt.isEmpty == false)
    #expect(reviewed.learning == LearningState())
  }

  @Test
  func `relabels the linked correction examples`() async throws {
    try await correct(.review)
    try await CorpusManagement.relabel(id: reviewedLabelID(), label: .inbox, store: store)
    let corrections = try await state().corrections
    #expect(!corrections.isEmpty && corrections.allSatisfy { $0.label == .inbox })
  }

  @Test
  func `forgets the linked correction examples without reading mail`() async throws {
    try await correct(.review)
    let lookups = await adapter.lookups
    try await CorpusManagement.forget(id: reviewedLabelID(), store: store)
    #expect(try await state().corrections.isEmpty)
    #expect(await adapter.lookups == lookups)
  }

  @Test
  func `retains reviewed content without learning when retention is enabled`() async throws {
    await adapter.retain(try envelope())
    try await edit { $0.retainReviewedContent = true }
    try await correct(.inbox)
    let retained = try await state()
    #expect(await adapter.lookups == 1)
    #expect(retained.reviewedLabels.first?.message != nil)
    #expect(retained.corrections.last?.excerpt.isEmpty == false)
    #expect(retained.learning == LearningState())
  }

  @Test
  func `learns from a correction without retaining its content`() async throws {
    await adapter.retain(try envelope())
    try await edit { $0.bayes = true }
    try await correct(.spam)
    let learned = try await state()
    #expect(await adapter.lookups == 1)
    #expect(learned.reviewedLabels.first?.message == nil)
    #expect(learned.reviewedLabels.first?.sampleID != nil)
    #expect(learned.learning.samples.count == 1)
  }

  @Test
  func `undoes the latest correction's rules, learning and examples`() async throws {
    await adapter.retain(try envelope())
    try await correct(.inbox)
    let before = try await state()
    try await edit { $0.bayes = true }
    try await correct(.spam)
    let learned = try await state()
    #expect(try #require(learned.correctionUndo).isAvailable(in: learned))
    try await CorrectionUndo.apply(store: store)
    let undone = try await state()
    #expect(undone.rules == before.rules)
    #expect(undone.learning == before.learning)
    #expect(undone.corrections == before.corrections)
    #expect(undone.records.last?.correctionUndone == true)
    #expect(await adapter.actions.isEmpty)
  }

  @Test
  func `refuses undo after a later settings change`() async throws {
    try await correct(.junk)
    let corrected = try await state()
    #expect(try #require(corrected.correctionUndo).isAvailable(in: corrected))
    try await StateRepository.editSettings(store) { $0.strength = .conservative }
    await #expect(throws: UndoError.unavailable) {
      try await CorrectionUndo.apply(store: store)
    }
  }

  @Test
  func `forgets learning while retaining sender rules`() async throws {
    await adapter.retain(try envelope())
    try await edit { $0.bayes = true }
    try await correct(.spam)
    try await edit { $0.bayes = false }
    try await correct(.inbox)
    let before = try await state()
    #expect(!before.learning.samples.isEmpty)
    try await CorpusManagement.forget(id: reviewedLabelID(), store: store)
    let forgotten = try await state()
    #expect(forgotten.corrections.isEmpty)
    #expect(forgotten.learning.samples.isEmpty)
    #expect(forgotten.rules == before.rules && !forgotten.rules.isEmpty)
  }
}

@Suite
struct `Correction of selected mail` {
  private let store: Store
  private let adapter = RecordingAdapter()
  private let selected: MailEnvelope
  private let pipeline: Pipeline

  init() async throws {
    store = try testStore()
    selected = try envelope("authentic-contact")
    try await AuthenticationTrust.save(["mx.example"], accountID: "account-A", store: store)
    pipeline = Pipeline(
      store: store,
      classifier: MockClassifier(verdict: .init(label: .review, confidence: 50, reason: "unknown"))
    )
  }

  @Test
  func `classifies the user's own address instead of trusting it as a contact`() async throws {
    let sender = try MIMEParser().parse(selected.raw).fromAddress
    try await StateRepository.update(store) {
      $0.contactAddresses = [sender]
      $0.contactsUpdatedAt = .now
      $0.ownAddresses = [sender]
    }
    #expect(await pipeline.process(selected).path == .model)
  }

  @Test
  func `saves no record of a selected message whose correction fails`() async throws {
    await #expect(throws: CorrectionError.reviewRequiresAddressScope) {
      try await pipeline.correct(envelope: selected, label: .review, scope: .domain)
    }
    await #expect(throws: TrainingFolderError.planInactive) {
      try await pipeline.correct(envelope: selected, label: .junk, trainingPlanID: "missing")
    }
    #expect(try await StateRepository.load(store).records.isEmpty)
  }

  @Test
  func `corrects in dry run and decides later deliveries by the new rule`() async throws {
    let correction = try await pipeline.correct(envelope: selected, label: .inbox, adapter: adapter)
    #expect(correction.correctedLabel == .inbox)
    #expect(correction.outcome == .dryRun)
    #expect(await adapter.actions.isEmpty)
    let ruled = await pipeline.process(selected)
    #expect(ruled.path == .gate)
    #expect(ruled.decision.label == .inbox)
  }

  @Test
  func `undoes a batch together, except corrections saved before another change`() async throws {
    let batch = CorrectionBatch()
    let retained = try await pipeline.correct(envelope: selected, label: .junk, batch: batch)
    try await StateRepository.editSettings(store) { $0.strength = .conservative }
    let before = try await StateRepository.load(store)
    var undone: [DecisionRecord] = []
    for name in ["filler-spam", "stranger-cart"] {
      undone.append(
        try await pipeline.correct(envelope: envelope(name), label: .junk, batch: batch)
      )
    }
    let undo = try await CorrectionUndo.apply(store: store)
    #expect(undo.correctionCount == 2 && undo.retainedCount == 1)
    let after = try await StateRepository.load(store)
    #expect(after.rules == before.rules && after.rules.count == 1)
    let records = Dictionary(uniqueKeysWithValues: after.records.map { ($0.id, $0) })
    #expect(undone.allSatisfy { records[$0.id]?.correctionUndone == true })
    #expect(records[retained.id]?.correctionUndone == false)
  }
}

/// What correcting an aligned, trusted sender's message to an intent leaves behind.
struct IntentEffects: Sendable, CustomTestStringConvertible {
  static let all = [
    Self(
      intent: .good,
      rule: .allow,
      quotable: true,
      category: nil,
      threat: nil,
      trainsStatistics: true
    ),
    Self(
      intent: .unwantedSender,
      rule: .block,
      quotable: false,
      category: nil,
      threat: nil,
      trainsStatistics: false
    ),
    Self(
      intent: .unwantedMarketing,
      rule: nil,
      quotable: false,
      category: nil,
      threat: nil,
      trainsStatistics: false
    ),
    Self(
      intent: .spam,
      rule: .block,
      quotable: true,
      category: .spam,
      threat: .spam,
      trainsStatistics: true
    ),
    Self(
      intent: .phishing,
      rule: nil,
      quotable: true,
      category: .scam,
      threat: .phishing,
      trainsStatistics: true
    )
  ]

  let intent: CorrectionIntent
  let rule: RuleDisposition?
  let quotable: Bool
  let category: MailCategory?
  let threat: ThreatKind?
  let trainsStatistics: Bool

  var testDescription: String { intent.rawValue }
}

@Suite
struct `Correction by intent` {
  private static let retailer = "example.net"
  private let store: Store
  private let pipeline: Pipeline

  init() async throws {
    store = try testStore()
    try await StateRepository.editSettings(store) { $0.advancedOptions.bayes = true }
    try await AuthenticationTrust.save(["mx.example"], accountID: "account-A", store: store)
    pipeline = Pipeline(
      store: store,
      classifier: MockClassifier(verdict: .init(label: .review, confidence: 50, reason: "unknown"))
    )
  }

  private func state() async throws -> AppState { try await StateRepository.load(store) }

  @discardableResult
  private func correct(
    _ intent: CorrectionIntent,
    _ name: String = "authentic-contact",
    scope: RuleScope = .address
  ) async throws -> DecisionRecord {
    try await pipeline.correct(envelope: envelope(name), intent: intent, scope: scope)
  }

  private func save(
    rules: [SenderRule] = [],
    categoryRules: [SenderCategoryRule] = []
  ) async throws {
    try await StateRepository.update(store, loading: StateSlices([.categoryRules])) {
      $0.rules = rules; $0.senderCategoryRules = categoryRules
    }
  }

  private func retailerRules(_ disposition: RuleDisposition) -> [SenderRule] {
    [
      SenderRule(scope: .address, value: "colleague@example.net", disposition: disposition),
      SenderRule(scope: .domain, value: Self.retailer, disposition: disposition)
    ]
  }

  private func mail(from address: String) throws -> MailEnvelope {
    let raw = Data(
      "From: Shop <\(address)>\nSubject: Sale\nMessage-ID: <\(UUID())>\n\nBuy now\n".utf8
    )
    return MailEnvelope(
      identity: .init(accountID: "account-A", contentHash: stableHash(raw)),
      raw: raw
    )
  }

  @Test(arguments: IntentEffects.all)
  func `compiles each intent into its rule, example, statistics and reviewed label`(
    _ effects: IntentEffects
  ) async throws {
    let correction = try await correct(effects.intent)
    let saved = try await state()
    let example = try #require(saved.corrections.first)
    let reviewed = try #require(saved.reviewedLabels.first)
    #expect(saved.rules.map(\.disposition) == (effects.rule.map { [$0] } ?? []))
    #expect(example.intent == effects.intent)
    #expect(example.isQuotable(inAccount: "account-A") == effects.quotable)
    #expect(example.category == effects.category)
    #expect(saved.learning.samples.count == (effects.trainsStatistics ? 1 : 0))
    #expect(reviewed.label == effects.intent.label)
    #expect(reviewed.intent == effects.intent && reviewed.threat == effects.threat)
    #expect(correction.decision.reason == .userCorrection(scope: .address, intent: effects.intent))
  }

  @Test(arguments: [("authentic-contact", true), ("forged-contact", false)])
  func `blocks a spam sender only when its authentication is trusted and aligned`(
    name: String,
    blocks: Bool
  ) async throws {
    try await correct(.spam, name)
    #expect(try await state().rules.map(\.disposition) == (blocks ? [.block] : []))
  }

  @Test(arguments: [CorrectionIntent.good, .unwantedSender, .spam])
  func `saves no rule for the user's own address but still teaches the example`(
    _ intent: CorrectionIntent
  ) async throws {
    let sender = try MIMEParser().parse(envelope("authentic-contact").raw).fromAddress
    try await StateRepository.update(store) { $0.ownAddresses = [sender.uppercased()] }
    try await correct(intent)
    let saved = try await state()
    #expect(saved.rules.isEmpty)
    #expect(saved.corrections.map(\.intent) == [intent])
  }

  @Test
  func `forgets an earlier Good sample when the same message becomes an Unwanted Sender`()
    async throws
  {
    try await correct(.good)
    #expect(try await state().learning.samples.count == 1)
    try await correct(.unwantedSender)
    let saved = try await state()
    #expect(saved.learning.samples.isEmpty && saved.learning.fingerprints.isEmpty)
    #expect(saved.reviewedLabels.map(\.intent) == [.unwantedSender])
  }

  @Test
  func `keeps sender preferences out of relabeled and rebuilt learning`() async throws {
    try await correct(.unwantedMarketing)
    let id = try #require(await state().reviewedLabels.first?.id)
    try await CorpusManagement.relabel(id: id, label: .inbox, store: store)
    try await CorpusManagement.rebuildLearning(store: store)
    let saved = try await state()
    #expect(saved.learning.samples.isEmpty)
    #expect(saved.reviewedLabels.first?.intent == nil)
    #expect(saved.corrections.map(\.label) == [.inbox])
  }

  @Test(arguments: [("authentic-contact", true), ("forged-contact", false)])
  func `junks marketing by category and clears whole-sender rules only for a verified sender`(
    name: String,
    verified: Bool
  ) async throws {
    let existing = SenderCategoryRule(
      scope: .domain,
      value: Self.retailer,
      categories: [.newsletter]
    )
    try await save(rules: retailerRules(.allow) + retailerRules(.block), categoryRules: [existing])
    try await correct(.unwantedMarketing, name)
    let saved = try await state()
    let rule = try #require(saved.senderCategoryRules.first)
    #expect(saved.senderCategoryRules.count == 1)
    #expect(rule.scope == .domain && rule.value == Self.retailer)
    #expect(rule.categories == [.newsletter, .promotion])
    #expect(saved.rules.isEmpty == verified)
  }

  @Test
  func `scopes marketing from a shared mailbox provider to its address`() async throws {
    _ = try await pipeline.correct(
      envelope: mail(from: "deals@gmail.com"),
      intent: .unwantedMarketing
    )
    let rule = try #require(try await state().senderCategoryRules.first)
    #expect(rule.scope == .address && rule.value == "deals@gmail.com")
  }

  @Test
  func `saves no category rule for the user's own address`() async throws {
    try await StateRepository.update(store) { $0.ownAddresses = ["colleague@example.net"] }
    try await correct(.unwantedMarketing)
    #expect(try await state().senderCategoryRules.isEmpty)
  }

  @Test(arguments: [true, false])
  func `saves no Allow for Good where a category rule would be freed, and drops its category`(
    hasRule: Bool
  ) async throws {
    let verdict = Verdict(
      label: .review,
      category: .promotion,
      categoryConfidence: 95,
      confidence: 50,
      reason: "sale"
    )
    let classifying = Pipeline(store: store, classifier: MockClassifier(verdict: verdict))
    let record = await classifying.process(try envelope("authentic-contact"))
    try await save(
      rules: [SenderRule(scope: .address, value: "colleague@example.net", disposition: .block)],
      categoryRules: hasRule
        ? [SenderCategoryRule(scope: .domain, value: Self.retailer, categories: [.promotion])] : []
    )
    _ = try await classifying.correct(recordID: record.id, intent: .good)
    let saved = try await state()
    #expect(saved.rules.map(\.disposition) == (hasRule ? [] : [.allow]))
    #expect(saved.corrections.last?.category == (hasRule ? nil : .promotion))
  }

  @Test
  func `removes a domain's category rule when the whole domain is allowed`() async throws {
    try await save(
      categoryRules: [
        SenderCategoryRule(scope: .domain, value: Self.retailer, categories: [.promotion])
      ]
    )
    try await correct(.good, scope: .domain)
    let saved = try await state()
    #expect(saved.senderCategoryRules.isEmpty)
    #expect(saved.rules.map(\.id) == ["domain:" + Self.retailer])
  }

  @Test
  func `removes the sender's category rule when blocking the sender`() async throws {
    try await save(
      categoryRules: [
        SenderCategoryRule(
          scope: .address,
          value: "colleague@example.net",
          categories: [.promotion]
        )
      ]
    )
    try await correct(.unwantedSender)
    #expect(try await state().senderCategoryRules.isEmpty)
  }

  @Test
  func `undoes marketing by restoring its category rule and the whole-sender rules`() async throws {
    try await save(rules: retailerRules(.allow) + retailerRules(.block))
    let before = try await state()
    try await correct(.unwantedMarketing)
    #expect(try await state().rules.isEmpty)
    try await CorrectionUndo.apply(store: store)
    let undone = try await state()
    #expect(undone.rules == before.rules)
    #expect(undone.senderCategoryRules.isEmpty)
  }

  @Test(arguments: [CorrectionIntent.unwantedMarketing, .spam, .phishing])
  func `refuses a domain scope for intents that never block a domain`(
    _ intent: CorrectionIntent
  ) async {
    await #expect(throws: CorrectionError.domainScopeUnsupported) {
      try await correct(intent, scope: .domain)
    }
  }

  @Test(arguments: [
    (CorrectionIntent.phishing, "authentic-contact", true), (.phishing, "forged-contact", false),
    (.spam, "authentic-contact", false), (.spam, "forged-contact", false)
  ])
  func `reports a domain Allow rule only where no new rule or missing authentication overrides it`(
    intent: CorrectionIntent,
    name: String,
    reported: Bool
  ) async throws {
    let sender = try MIMEParser().parse(envelope(name).raw).fromAddress
    let domain = try #require(DomainResolver().domain(ofAddress: sender))
    try await StateRepository.update(store) {
      $0.rules = [SenderRule(scope: .domain, value: domain, disposition: .allow)]
    }
    let correction = try await correct(intent, name)
    #expect(try await pipeline.overridingRule(for: correction)?.scope == (reported ? .domain : nil))
  }
}

@Test
func `normalizes saved trust exclusions`() async throws {
  let store = try testStore()
  try await TrustExclusions.save(" ALIAS@EXAMPLE.ORG \nfriend@example.org", store: store)
  #expect(
    try await StateRepository.load(store).settings.mailOptions.trustExclusions
      == ["alias@example.org", "friend@example.org"]
  )
}

@Test
func `rejects trust exclusions containing an invalid address without saving`() async throws {
  let store = try testStore()
  let before = try await StateRepository.load(store)
  await #expect(throws: TrustExclusionError.invalidAddress("not an address")) {
    try await TrustExclusions.save("valid@example.org\nnot an address", store: store)
  }
  #expect(try await StateRepository.load(store).revision == before.revision)
}
