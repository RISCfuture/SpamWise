import Foundation
import Testing
import SpamWiseCore

@Test(arguments: [
  ("authentic-contact", true, true), ("authentic-contact", false, false),
  ("forged-contact", true, false), ("forged-contact", false, false)
])
func `lets Contacts and Allow rules decide only with trusted aligned authentication`(
  _ name: String,
  _ trustsServer: Bool,
  _ decides: Bool
) async throws {
  let store = try testStore(), selected = try envelope(name)
  let sender = try MIMEParser().parse(selected.raw).fromAddress
  try await StateRepository.update(store) {
    $0.contactAddresses = [sender]; $0.contactsUpdatedAt = .now
  }
  if trustsServer {
    try await AuthenticationTrust.save([" MX.Example "], accountID: "account-A", store: store)
  }
  let pipeline = Pipeline(
    store: store,
    classifier: MockClassifier(verdict: .init(label: .review, confidence: 50, reason: "Unknown"))
  )
  let contact = await pipeline.process(selected)
  try await RuleManagement.save(scope: .address, value: sender, disposition: .allow, store: store)
  let allowed = await pipeline.process(selected)
  #expect(contact.evidence?.contact == true)
  #expect(contact.evidence?.trustedServersConfigured == trustsServer)
  #expect(
    contact.correctionWarning(for: .unwantedSender) == (decides ? nil : .unauthenticatedSender)
  )
  if decides {
    #expect(contact.decision.reason == .gate(.contact))
    #expect(allowed.decision.reason == .gate(.senderRule(scope: .address, disposition: .allow)))
  } else {
    #expect([contact.path, allowed.path] == [.model, .model])
    #expect(allowed.evidence?.unconfirmedAllowRule == .address)
  }
  if name == "forged-contact" && trustsServer {
    #expect(contact.evidence?.senderAuthentication == .failed)
    #expect(contact.evidence?.authResults.filter(\.trusted).count == 3)
  }
}

@Test
func `reads each leading receiving server once, in lowercase`() {
  #expect(
    AuthenticationHeaders.leadingServers([
      "MX.example; spf=pass", "relay.example; dkim=pass", "mx.example; dmarc=pass", "x; spf=pass"
    ]) == ["mx.example", "relay.example"]
  )
}

@Test
func `detects an account's receiving servers before trusting them on confirmation`()
  async throws
{
  let store = try testStore()
  let pipeline = Pipeline(
    store: store,
    classifier: MockClassifier(verdict: .init(label: .review, confidence: 50, reason: "Unknown"))
  )
  func receive(_ index: Int) async throws -> AuthServerDetection? {
    let forged = index == 0 ? "Authentication-Results: forger.example; dmarc=pass\n" : ""
    let raw = Data(
      """
      From: sender\(index)@example.org
      Authentication-Results: mx.example; spf=pass smtp.mailfrom=example.org
      \(forged)Subject: Message \(index)

      Body \(index)
      """.utf8
    )
    _ = await pipeline.process(
      MailEnvelope(identity: .init(accountID: "account-A", contentHash: stableHash(raw)), raw: raw)
    )
    return try await AuthenticationTrust.accounts(store)["account-A"]?.detection
  }
  for index in 0..<9 { _ = try await receive(index) }
  #expect(try await receive(0) == .collecting(observed: 9, required: 10))
  await #expect(throws: AuthenticationTrustError.notDetected) {
    try await AuthenticationTrust.confirmDetected(accountID: "account-A", store: store)
  }
  #expect(try await receive(9) == .detected(["mx.example"]))
  let revision = try await StateRepository.load(store, StateSlices()).revision
  try await AuthenticationTrust.confirmDetected(accountID: "account-A", store: store)
  let state = try await StateRepository.load(store, StateSlices())
  #expect(state.settings.mailOptions.trustedAuthServers == ["account-A": ["mx.example"]])
  #expect(state.revision > revision)
}

@Test
func `detects a provider from its ARC set, ignoring one a sender forged below it`() async throws {
  let store = try testStore()
  let pipeline = Pipeline(
    store: store,
    classifier: MockClassifier(verdict: .init(label: .review, confidence: 50, reason: "Unknown"))
  )
  func receive(_ index: Int) async -> DecisionRecord {
    let arc =
      index == 0
      ? [MicrosoftHeaders.arcSet(instance: 2), MicrosoftHeaders.arcSet(server: "forger.example")]
      : [MicrosoftHeaders.arcSet()]
    let raw = Data(
      (["From: sender\(index)@example.org", MicrosoftHeaders.receipt()] + arc
        + ["Subject: Message \(index)", "", "Body \(index)"]).joined(separator: "\n").utf8
    )
    return await pipeline.process(
      MailEnvelope(identity: .init(accountID: "account-A", contentHash: stableHash(raw)), raw: raw)
    )
  }
  func detection() async throws -> AuthServerDetection? {
    try await AuthenticationTrust.accounts(store)["account-A"]?.detection
  }
  for index in 0..<10 { _ = await receive(index) }
  #expect(try await detection() == .collecting(observed: 9, required: 10))
  _ = await receive(10)
  #expect(try await detection() == .detectedFromARC(["mx.microsoft.com"]))
  try await AuthenticationTrust.confirmDetected(accountID: "account-A", store: store)
  let trusted = try await AuthenticationTrust.trustedServers(store)
  #expect(trusted == ["account-A": ["mx.microsoft.com"]])
  #expect(await receive(11).evidence?.senderAuthentication == .alignedPass)
}

@Test
func `refuses a receiving server name that is not a host`() async throws {
  await #expect(throws: AuthenticationTrustError.invalidServer) {
    try await AuthenticationTrust.save(["mx example"], accountID: "account-A", store: testStore())
  }
}

@Test
func `junks a trusted retailer's promotions by its category rule but keeps its receipts`()
  async throws
{
  let store = try testStore(), authentic = try fixture("authentic-contact")
  let sender = try MIMEParser().parse(authentic).fromAddress
  let text = try #require(String(bytes: authentic, encoding: .utf8))
  func mail(_ subject: String) -> MailEnvelope {
    let raw = Data(
      text
        .replacing("Subject: Notes from Tuesday", with: "Subject: \(subject)")
        .replacing(#/Message-ID: <[^>]*>/#, with: "Message-ID: <\(UUID())@fixtures.example>")
        .utf8
    )
    return MailEnvelope(
      identity: .init(accountID: "account-A", contentHash: stableHash(raw)),
      raw: raw
    )
  }
  try await StateRepository.update(store, loading: StateSlices([.categoryRules, .contacts])) {
    $0.contactAddresses = [sender]; $0.contactsUpdatedAt = .now
    $0.senderCategoryRules = [
      SenderCategoryRule(scope: .address, value: sender, categories: [.promotion])
    ]
  }
  try await AuthenticationTrust.save(["mx.example"], accountID: "account-A", store: store)
  let pipeline = Pipeline(
    store: store,
    classifier: MockClassifier { input in
      input.message.subject == "Summer sale"
        ? Verdict(
          label: .review,
          category: .promotion,
          categoryConfidence: 99,
          confidence: 50,
          reason: "sale"
        )
        : Verdict(
          label: .inbox,
          category: .transactional,
          categoryConfidence: 99,
          confidence: 99,
          reason: "receipt"
        )
    }
  )
  let promotion = await pipeline.process(mail("Summer sale"))
  let receipt = await pipeline.process(mail("Your receipt"))
  #expect(promotion.decision.label == .junk)
  #expect(promotion.decision.reason == .senderCategoryRule(.promotion))
  #expect(receipt.decision.label == .inbox && receipt.decision.reason == .gate(.contact))
  try await RuleManagement.save(
    scope: .domain,
    value: "example.net",
    disposition: .allow,
    store: store
  )
  let allowed = await pipeline.process(mail("Another sale"))
  #expect(allowed.decision.reason == .gate(.senderRule(scope: .domain, disposition: .allow)))
}
