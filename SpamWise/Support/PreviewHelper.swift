import Foundation
import MailIntegration
import SpamWiseCore

@MainActor
enum PreviewHelper {

  static var record: DecisionRecord {
    DecisionRecord(
      identity: .init(accountID: "preview", contentHash: "preview"),
      sender: "newsletter@example.org",
      subject: "Your weekly digest",
      verdict: .init(label: .review, confidence: 73, reason: "Relationship is unknown"),
      decision: .init(
        label: .review,
        action: .orangeFlag,
        reason: .model("Relationship is unknown")
      ),
      outcome: .dryRun,
      path: .model
    )
  }

  static var failedRecord: DecisionRecord {
    var record = DecisionRecord(
      identity: .init(accountID: "preview", contentHash: "failed-preview"),
      sender: "offers@shop.example",
      subject: "An unwanted offer",
      verdict: .init(label: .junk, confidence: 99, reason: "Repeated unwanted promotion"),
      decision: .init(
        label: .junk,
        action: .moveToJunk,
        reason: .model("Repeated unwanted promotion")
      ),
      outcome: .failed,
      path: .model
    )
    record.actionError = "Mail could not confirm the action."
    return record
  }

  static var sharedProviderRecord: DecisionRecord {
    let raw = Data("From: friend@gmail.com\r\nSubject: Dinner\r\n\r\nSee you at seven".utf8)
    return DecisionRecord(
      identity: .init(accountID: "preview", contentHash: "shared-provider-preview"),
      sender: "friend@gmail.com",
      subject: "Dinner",
      evidence: (try? MIMEParser().parse(raw)).map { EvidenceBundle(message: $0) },
      decision: .init(
        label: .review,
        action: .orangeFlag,
        reason: .model("Relationship is unknown")
      ),
      outcome: .dryRun,
      path: .model
    )
  }

  static var unclassifiedRecord: DecisionRecord {
    DecisionRecord(
      identity: .init(accountID: "preview", contentHash: "unclassified-preview"),
      decision: .init(label: nil, action: .none, reason: .classificationFailed(.consentRequired)),
      outcome: .unclassified
    )
  }

  /// An assessment that detected a credential lure.
  static var threatAssessment: ThreatAssessment? {
    threatAssessment(findings: [
      .init(
        kind: .phishing,
        status: .detected,
        reason: "Synthetic credential lure",
        coverage: "Preview text only"
      )
    ])
  }

  /// An assessment that ran and detected nothing.
  static var clearThreatAssessment: ThreatAssessment? {
    threatAssessment(findings: [
      .init(kind: .phishing, status: .notDetected, reason: "No lure", coverage: "Preview text only")
    ])
  }

  /// The offer to move every promotion to Junk after one was corrected there.
  static var categoryFollowUp: CategoryFollowUp? {
    var promotion = record
    promotion.verdict = .init(
      label: .review,
      category: .promotion,
      confidence: 73,
      reason: "Store promotion"
    )
    return CategoryFollowUp(correcting: promotion, to: .unwantedMarketing, current: .defaults)
  }

  /// Configuration changes: a settings edit, a Block rule and a correction.
  static var auditEvents: [AuditEvent] {
    [
      AuditEvent(revision: 1, change: .settingsChanged(fields: ["dryRun"])),
      AuditEvent(
        revision: 2,
        change: .senderRuleSaved(scope: .domain, value: "shop.example", disposition: .block)
      ),
      AuditEvent(
        revision: 3,
        change: .corrected(scope: .address, sender: "news@club.example", label: .inbox, intent: .good)
      )
    ]
  }

  static var correctedRecord: DecisionRecord {
    var record = failedRecord
    record.correctedLabel = .inbox
    return record
  }

  static var assessedRecord: DecisionRecord {
    var record = failedRecord
    record.threats = threatAssessment
    return record
  }

  static var corrections: [CorrectionExample] {
    [
      CorrectionExample(
        sender: "offers@shop.example",
        domain: "shop.example",
        subject: "Weekend clearance",
        excerpt: "Save on every order this weekend only.",
        label: .junk,
        promptScope: .account("preview")
      ),
      CorrectionExample(
        sender: "newsletter@shop.example",
        domain: "shop.example",
        subject: "A new collection",
        excerpt: "Meet our new autumn collection.",
        label: .junk,
        promptScope: .account("preview")
      ),
      CorrectionExample(
        sender: "offers@shop.example",
        domain: "shop.example",
        subject: "Last chance savings",
        excerpt: "Your last chance to save ends tonight.",
        label: .junk,
        promptScope: .account("preview")
      )
    ]
  }

  static var rule: SenderRule {
    .init(scope: .address, value: "newsletter@example.org", disposition: .allow)
  }
  static var contentRule: ContentRule {
    var rule = ContentRule()
    rule.pattern = "weekend clearance"
    return rule
  }

  static var reviewedLabels: [ReviewedLabel] {
    var imported = ReviewedLabel(
      identity: .init(accountID: nil, contentHash: "imported-preview"),
      label: .junk
    )
    imported.origin = .reviewedImport
    return [
      ReviewedLabel(identity: .init(accountID: "preview", contentHash: "preview"), label: .inbox),
      imported
    ]
  }

  /// Parsed selected or Junk messages: a promotion, a newsletter and an unreadable message.
  static var reviewMessages: [ReviewMessage] {
    [
      reviewMessage("offers@shop.example", "Weekend clearance", "Save on every order."),
      reviewMessage("news@club.example", "Club news", "Our autumn meeting is on Friday."),
      ReviewMessage(
        envelope: MailEnvelope(
          identity: .init(accountID: "preview", contentHash: "unreadable"),
          raw: Data()
        ),
        subject: nil,
        sender: nil,
        text: nil
      )
    ]
  }

  static var selectionResults: [SelectionCorrectionResult] {
    let messages = reviewMessages
    var moved = record
    moved.outcome = .applied
    return [
      .init(message: messages[0], outcome: .corrected(moved, conflict: nil)),
      .init(
        message: messages[1],
        outcome: .corrected(
          failedRecord,
          conflict: SenderRule(scope: .domain, value: "club.example", disposition: .allow)
        )
      ),
      .init(message: messages[2], outcome: .skipped(.unreadable))
    ]
  }

  static var unverifiedSelection: SelectionBatch {
    let messages = reviewMessages
    return SelectionBatch(
      intent: .unwantedSender,
      scope: .address,
      messages: messages,
      unverifiedIDs: [messages[0].id],
      unreadableCount: 0
    )
  }

  static func spamhaus(_ transport: SpamhausTransport) -> ExternalEvidenceSettings {
    var configuration = ExternalEvidenceSettings()
    configuration.spamhausTransport = transport
    return configuration
  }

  /// Feature models over preview services, without a store, with fixture Activity and state.
  static func model(
    onboarding: Bool = false,
    paused: Bool = false,
    empty: Bool = false,
    transport: MailTransport = .appleMail,
    backend: ModelBackend = .claude,
    suggestions: Bool = false,
    reviewed: Bool = false,
    spendingLimitReached: Bool = false
  ) -> AppModel {
    let model = AppModel(services: .preview(), activityFixtures: empty ? [] : [record])
    let shared = model.shared
    shared.spending = spending(limitReached: spendingLimitReached)
    shared.state.settings.onboardingComplete = !onboarding
    shared.state.settings.paused = paused
    shared.state.settings.advancedOptions.transport = transport
    shared.state.settings.advancedOptions.backend = backend
    shared.state.rules = empty ? [] : [rule]
    shared.state.corrections = suggestions ? corrections : []
    shared.state.reviewedLabels = reviewed ? reviewedLabels : []
    return model
  }

  /**
   A dry run with a Junk, a Review and a Good decision and one unreadable message, or, with
   `consentRequired`, a message left unclassified because mail sharing is off instead.
   */
  static func dryRun(consentRequired: Bool = false) -> MailPreview {
    var junk = failedRecord
    junk.outcome = .dryRun
    junk.actionError = nil
    var good = sharedProviderRecord
    good.decision = .init(label: .inbox, action: .none, reason: .gate(.contact))
    good.outcome = .noAction
    return MailPreview(
      records: [junk, record, good] + (consentRequired ? [unclassifiedRecord] : []),
      unavailableCount: consentRequired ? 0 : 1
    )
  }

  /// A Junk review showing one page with each kind of provenance.
  static func junkReview() -> JunkReviewModel {
    let review = model().junkReview
    let messages = reviewMessages
    review.preview(
      accountID: "preview",
      rows: [
        JunkReviewRow(message: messages[0], provenance: .spamWise(.model("Repeated promotion"))),
        JunkReviewRow(message: messages[1], provenance: .elsewhere),
        JunkReviewRow(message: messages[2], provenance: .unknown)
      ],
      total: 45
    )
    return review
  }

  private static func reviewMessage(_ sender: String, _ subject: String, _ text: String)
    -> ReviewMessage
  {
    ReviewMessage(
      envelope: MailEnvelope(
        identity: .init(accountID: "preview", contentHash: subject),
        raw: Data()
      ),
      subject: subject,
      sender: sender,
      text: text
    )
  }

  /// Two Apple Mail accounts with scan health and trust: iCloud detected, Gmail trusted.
  static func accountsModel(failing: Bool = false) -> AppModel {
    let model = model()
    model.mail.accounts = [
      MailAccount(id: "icloud", name: "iCloud", addresses: ["me@icloud.example"]),
      MailAccount(id: "gmail", name: "Gmail", addresses: ["me@gmail.example"])
    ]
    model.shared.scanHealth = [
      "icloud": checkedHealth(name: "iCloud"),
      "gmail": failing ? failingHealth(name: "Gmail") : checkedHealth(name: "Gmail")
    ]
    model.shared.state.settings.validatedAccounts = ["gmail"]
    model.trust.accounts = [
      "icloud": .init(trustedServers: [], detection: .detected(["mx.icloud.example"])),
      "gmail": .init(trustedServers: ["mx.google.com"], detection: .detected(["mx.google.com"]))
    ]
    return model
  }

  /// Saved folder plans: one filtering, one whose folder Mail no longer lists.
  static func foldersModel() -> AppModel {
    let model = accountsModel()
    var orders = MailFolderPlan(folder: .init(accountID: "icloud", path: ["Orders"]))
    orders.enabled = true
    let receipts = MailFolderPlan(folder: .init(accountID: "gmail", path: ["Receipts"]))
    model.shared.state.settings.mailOptions.folderPlans = [orders, receipts]
    var entries = TrainingFolderSet.intents.map { intent in
      TrainingFolderSet.Entry(
        intent: intent,
        folder: .init(
          accountID: "icloud",
          path: [TrainingFolderSet.parentName, TrainingFolders.leafName(for: intent)]
        )
      )
    }
    for index in entries.indices.dropLast() { entries[index].baselineValidated = true }
    model.shared.state.settings.mailOptions.trainingFolders["icloud"] = TrainingFolderSet(
      entries: entries
    )
    return model
  }

  /// Storage with two set-aside documents awaiting recovery.
  static func recoveryModel() -> AppModel {
    let model = model()
    let entries = Data(
      """
      [{"source": "rules", "date": 782000000, "byteCount": 18432},
       {"source": "application-v1", "date": 781990000, "byteCount": 512000}]
      """.utf8
    )
    model.shared.recoveryEntries =
      (try? JSONDecoder().decode([StateRecovery.Entry].self, from: entries)) ?? []
    return model
  }

  /// Mailbox roles Mail reported for the preview account, whose incoming server is `server`.
  static func destinations(junk: [String], server: String = "imap.mail.me.com")
    -> MailDestinations
  {
    MailDestinations(accountID: "preview", inbox: ["INBOX"], junk: junk, server: server)
  }

  /// The preview account's mailbox roles as Mail reported `junk`, found when there is one.
  static func destinationsModel(junk: [String], server: String = "imap.mail.me.com") -> AppModel {
    let model = model()
    model.mail.preview(destinations: destinations(junk: junk, server: server))
    if junk.count == 1 { model.shared.state.settings.validatedAccounts = ["preview"] }
    return model
  }

  private static func threatAssessment(findings: [ThreatFinding]) -> ThreatAssessment? {
    let raw = Data("From: example@example.org\r\nSubject: Preview\r\n\r\nSynthetic preview".utf8)
    guard let message = try? MIMEParser().parse(raw) else { return nil }
    return try? ThreatAssessment(
      input: .init(message: message, accountID: "preview", evidence: .init(message: message)),
      detector: .init(
        implementation: "Preview",
        model: "Synthetic",
        preprocessing: "Text",
        policy: "Preview"
      ),
      findings: findings
    )
  }

  private static func checkedHealth(name: String) -> MailScanHealth {
    var health = MailScanHealth(accountName: name)
    health.inboxStart = .now.addingTimeInterval(-86_400)
    health.lastAttempt = .now.addingTimeInterval(-120)
    health.lastSuccess = health.lastAttempt
    health.observedTotal = 120
    health.nextOffset = 40
    health.coverage.classified = 18
    health.coverage.reviewed = 2
    return health
  }

  private static func failingHealth(name: String) -> MailScanHealth {
    var health = checkedHealth(name: name)
    health.recordFailure("Mail didn’t respond in time. Mail stays unchanged.")
    return health
  }

  static func spending(limitReached: Bool) -> MonthlySpending {
    var spending = MonthlySpending(month: .init(containing: .now))
    spending.committedMicroUSD = limitReached ? 5_000_000 : 1_380
    spending.limitMicroUSD = limitReached ? 5_000_000 : nil
    spending.limitReached = limitReached
    return spending
  }
}
