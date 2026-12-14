import Foundation
import Synchronization
import Testing
import SpamWiseCore

/// An in-memory client whose Inbox and folder pages are addressed newest first.
private actor StubSweepSource: PositionalInboxSource {
  private var inboxes: [String: [MailEnvelope]]
  private var folderMessages: [String: [MailEnvelope]] = [:]
  private var failures: [String: any Error] = [:]
  private let accountIDs: [String]
  private var missingFolders: Set<String> = []
  private var states: [String: [InboxMessageState]] = [:]
  private var orangeFlags: Set<String> = []
  private var trash: [MailEnvelope] = []
  /// The identity of each Trash lookup.
  private(set) var trashLookups: [MessageIdentity] = []
  /// The account of each Inbox state read.
  private(set) var stateReads: [String] = []
  /// The received-date window of each Inbox state read.
  private(set) var stateWindows: [(since: Date, before: Date?)] = []
  private(set) var actions: [MailAction] = []
  private(set) var folderPageReads: [String: Int] = [:]

  init(_ inboxes: [(String, [MailEnvelope])]) {
    accountIDs = inboxes.map(\.0)
    self.inboxes = Dictionary(uniqueKeysWithValues: inboxes)
  }

  static func message(
    _ account: String,
    _ index: Int,
    mailbox: String = "Inbox",
    from sender: String = "person@example.org"
  ) -> MailEnvelope {
    let raw = Data(
      """
      From: \(sender)\r
      Subject: Message \(index)\r
      Message-ID: <\(account)-\(index)@example.org>\r
      \r
      Hello \(index)
      """.utf8
    )
    return MailEnvelope(
      identity: .init(
        accountID: account,
        messageID: "<\(account)-\(index)@example.org>",
        localID: index,
        mailbox: mailbox,
        contentHash: stableHash(raw)
      ),
      raw: raw
    )
  }

  private static func page(_ messages: [MailEnvelope], offset: Int, limit: Int) -> MailPage {
    let rows = Array(messages.dropFirst(offset).prefix(limit))
    return MailPage(messages: rows, total: messages.count, visitedCount: rows.count)
  }

  func fail(_ accountID: String, with error: any Error) { failures[accountID] = error }
  func deliver(_ envelope: MailEnvelope, to accountID: String) {
    inboxes[accountID, default: []].insert(envelope, at: 0)
  }
  func remove(_ folder: MailFolder) { missingFolders.insert(folder.id) }
  /// Takes the message out of every Inbox, as when it was moved elsewhere.
  func moveOut(_ envelope: MailEnvelope) {
    for account in inboxes.keys {
      inboxes[account]?.removeAll { $0.identity.key == envelope.identity.key }
    }
  }
  /// Takes the message out of every Inbox and into Trash, as when the user deleted it.
  func moveToTrash(_ envelope: MailEnvelope) {
    moveOut(envelope)
    trash.append(envelope)
  }
  func trashedCopy(of identity: MessageIdentity) -> MailEnvelope? {
    trashLookups.append(identity)
    return trash.first { $0.identity.key == identity.key }
  }
  func report(_ messageStates: [InboxMessageState], for accountID: String) {
    states[accountID] = messageStates
  }
  func forgetOrangeFlags() { orangeFlags = [] }
  func inboxStates(accountID: String, receivedSince: Date, receivedBefore: Date?)
    -> [InboxMessageState]?
  {
    stateReads.append(accountID)
    stateWindows.append((receivedSince, receivedBefore))
    return states[accountID]
  }
  func recordsOrangeFlag(on identity: MessageIdentity) -> Bool {
    orangeFlags.contains(identity.key)
  }
  func forgetOrangeFlag(on identity: MessageIdentity) { orangeFlags.remove(identity.key) }
  func place(_ envelopes: [MailEnvelope], in folder: MailFolder) {
    folderMessages[folder.id] = envelopes
  }

  func sweepAccounts() throws -> [MailAccount] {
    accountIDs.map { MailAccount(id: $0, name: $0) }
  }
  func inboxSweepPage(accountID: String, offset: Int, limit: Int, since _: Date?) throws
    -> MailPage
  {
    if let failure = failures[accountID] { throw failure }
    return Self.page(inboxes[accountID] ?? [], offset: offset, limit: limit)
  }
  func folderPage(_ folder: MailFolder, offset: Int, limit: Int, since _: Date?) throws
    -> MailPage
  {
    folderPageReads[folder.id, default: 0] += 1
    if missingFolders.contains(folder.id) { throw IntegrationError.folderUnresolved }
    return Self.page(folderMessages[folder.id] ?? [], offset: offset, limit: limit)
  }
  func historyPage(accountID _: String, mailbox _: HistoryMailbox, offset _: Int, limit _: Int)
    throws -> MailPage
  {
    MailPage(messages: [], total: 0, visitedCount: 0)
  }
  func lookup(_ identity: MessageIdentity) throws -> MailEnvelope? {
    (inboxes.values.flatMap(\.self) + folderMessages.values.flatMap(\.self)).first {
      $0.identity.key == identity.key
    }
  }
  func recentMessages(limit _: Int) throws -> [MailEnvelope] { [] }
  /// Records `action`; a move takes the message out of every folder.
  func perform(_ action: MailAction, for identity: MessageIdentity) throws -> ActionReceipt {
    actions.append(action)
    if action == .orangeFlag { orangeFlags.insert(identity.key) }
    if [.moveToJunk, .moveToInbox].contains(action) {
      for folder in folderMessages.keys {
        folderMessages[folder]?.removeAll { $0.identity.key == identity.key }
      }
    }
    return ActionReceipt(confirmed: true)
  }
}

/// A clock the test moves forward.
private final class TestClock: Sendable {
  private let current = Mutex(Date())
  var now: Date { current.withLock { $0 } }

  func advance(by seconds: TimeInterval) { current.withLock { $0.addTimeInterval(seconds) } }
}

/// Subjects in the order the classifier received them.
private final class ClassifiedSubjects: Sendable {
  private let subjects = Mutex<[String]>([])
  var all: [String] { subjects.withLock { $0 } }

  func append(_ subject: String) { subjects.withLock { $0.append(subject) } }
}

@Suite
struct `Mail sweeper` {
  private let store: Store
  private let classified = ClassifiedSubjects()

  init() throws { store = try testStore() }

  private func sweeper(_ source: StubSweepSource, label: MailLabel = .inbox) -> MailSweeper {
    sweeper(source) { _ in label }
  }

  /// A sweeper whose classifier labels each message by its subject, as mail of `category`.
  private func sweeper(
    _ source: StubSweepSource,
    category: MailCategory = .unknown,
    clock: TestClock? = nil,
    labelling label: @escaping @Sendable (String) -> MailLabel
  ) -> MailSweeper {
    MailSweeper(
      source: source,
      store: store,
      pipeline: pipeline(category: category, labelling: label),
      now: { clock?.now ?? .now }
    )
  }

  private func pipeline(
    category: MailCategory = .unknown,
    labelling label: @escaping @Sendable (String) -> MailLabel
  ) -> Pipeline {
    let classified = classified
    return Pipeline(
      store: store,
      classifier: MockClassifier(operation: { input in
        classified.append(input.message.subject)
        return Verdict(
          label: label(input.message.subject),
          category: category,
          categoryConfidence: category == .unknown ? nil : 99,
          confidence: 99,
          reason: "fixture"
        )
      })
    )
  }

  /// Saves an enabled filtering plan for `folder` and turns on live actions for its account.
  private func filterLive(_ folder: MailFolder) async throws {
    var plan = MailFolderPlan(folder: folder)
    plan.enabled = true
    plan.startDate = .distantPast
    let saved = plan
    try await StateRepository.editSettings(store) {
      $0.mailOptions.folderPlans = [saved]
      $0.validatedAccounts = [folder.accountID]
      $0.dryRun = false
    }
  }

  /// Saves an enabled training set with validated baselines for `accountID`, returning its folders by intent.
  @discardableResult
  private func savedTrainingFolders(_ accountID: String = "account", enabled: Bool = true)
    async throws -> [CorrectionIntent: MailFolder]
  {
    var set = TrainingFolderSet(
      entries: TrainingFolderSet.intents.map { intent in
        var entry = TrainingFolderSet.Entry(
          intent: intent,
          folder: .init(
            accountID: accountID,
            path: [TrainingFolderSet.parentName, TrainingFolders.leafName(for: intent)]
          )
        )
        entry.baselineValidated = true
        return entry
      }
    )
    set.enabled = enabled
    let saved = set
    try await StateRepository.editSettings(store) {
      $0.mailOptions.trainingFolders[accountID] = saved
    }
    return Dictionary(uniqueKeysWithValues: set.entries.map { ($0.intent, $0.folder) })
  }

  /// Turns on live actions for `accountID`.
  private func goLive(_ accountID: String) async throws {
    try await StateRepository.editSettings(store) {
      $0.validatedAccounts = [accountID]
      $0.dryRun = false
    }
  }

  private func records() async throws -> [DecisionRecord] {
    try await StateRepository.load(store, StateSlices(records: .all)).records
  }

  @Test
  func `classifies newest mail first across sweeps and isolates a failing account`() async throws {
    let source = StubSweepSource([
      ("broken", [StubSweepSource.message("broken", 1)]),
      ("account", (1...3).reversed().map { StubSweepSource.message("account", $0) })
    ])
    await source.fail("broken", with: IntegrationError.scriptFailed)
    let sweeper = sweeper(source)

    let first = try await sweeper.sweep(dryRun: true, limit: 2)
    #expect(first.sweptAccounts == 1 && first.failures == 1)
    #expect(classified.all == ["Message 3", "Message 2", "Message 1"])
    let health = try await MailHealthRepository.load(store)
    #expect(health["broken"]?.failure != nil)
    #expect(health["broken"]?.consecutiveFailures == 1)
    #expect(health["account"]?.coverage.classified == 3)
    #expect(health["account"]?.nextOffset == 0)

    await source.deliver(StubSweepSource.message("account", 4), to: "account")
    try await sweeper.sweep(dryRun: true, limit: 2)
    #expect(classified.all == ["Message 3", "Message 2", "Message 1", "Message 4"])
    let state = try await StateRepository.load(store, StateSlices(histories: .all))
    #expect(state.histories["account"]?.received["example.org"] == 4)
  }

  @Test
  func `ends the sweep on cancellation without recording an account failure`() async throws {
    let source = StubSweepSource([
      ("cancelled", [StubSweepSource.message("cancelled", 1)]),
      ("later", [StubSweepSource.message("later", 1)])
    ])
    await source.fail("cancelled", with: CancellationError())
    await #expect(throws: CancellationError.self) {
      try await sweeper(source).sweep(dryRun: true, limit: 20)
    }
    let health = try await MailHealthRepository.load(store)
    #expect(health["cancelled"]?.failure == nil)
    #expect(health["later"] == nil)
    #expect(classified.all.isEmpty)
  }

  @Test
  func `trains past a placement that cannot be corrected and does not retry it every sweep`()
    async throws
  {
    let folder = try await savedTrainingFolders()[.unwantedSender]!
    let source = StubSweepSource([("account", [])])
    let mailbox = folder.path[1]
    await source.place(
      [
        StubSweepSource.message("account", 1, mailbox: mailbox, from: "not an address"),
        StubSweepSource.message("account", 2, mailbox: mailbox),
        StubSweepSource.message("account", 3, mailbox: mailbox)
      ],
      in: folder
    )
    let sweeper = sweeper(source)

    let first = try await sweeper.sweep(dryRun: true, limit: 20)
    #expect(first.failures == 0)
    let corrected = try await records().filter { $0.path == .correction }
    #expect(corrected.compactMap(\.identity.localID).sorted() == [2, 3])
    let health = try await MailHealthRepository.load(store, key: MailSweeper.healthKey(for: folder))
    #expect(health?.lastCompletedSweep != nil)
    #expect(health.map { [$0.coverage.classified, $0.coverage.unclassified] } == [2, 1])

    let recorded = try await records().count
    try await sweeper.sweep(dryRun: true, limit: 20)
    #expect(try await records().count == recorded)
  }

  @Test
  func `moves a training placement corrected in dry run once filtering acts on mail`()
    async throws
  {
    let folder = try await savedTrainingFolders()[.unwantedSender]!
    let source = StubSweepSource([("account", [])])
    await source.place([StubSweepSource.message("account", 1, mailbox: folder.path[1])], in: folder)
    let sweeper = sweeper(source)

    try await sweeper.sweep(dryRun: true, limit: 20)
    #expect(await source.actions.isEmpty)
    try await goLive(folder.accountID)
    for _ in 1...2 { try await sweeper.sweep(dryRun: false, limit: 20) }
    #expect(await source.actions == [.moveToJunk])
    #expect(
      try await StateRepository.load(store, StateSlices([.corrections])).corrections.count == 1
    )
  }

  @Test
  func `leaves a training placement in place once its dry-run correction is undone`()
    async throws
  {
    let folder = try await savedTrainingFolders()[.unwantedSender]!
    let source = StubSweepSource([("account", [])])
    await source.place([StubSweepSource.message("account", 1, mailbox: folder.path[1])], in: folder)
    let sweeper = sweeper(source)

    try await sweeper.sweep(dryRun: true, limit: 20)
    try await CorrectionUndo.apply(store: store)
    try await goLive(folder.accountID)
    for _ in 1...2 { try await sweeper.sweep(dryRun: false, limit: 20) }
    #expect(await source.actions.isEmpty)
  }

  @Test
  func `corrects one placement in each training folder as that folder's intent`() async throws {
    let folders = try await savedTrainingFolders()
    let source = StubSweepSource([("account", [])])
    var names: [CorrectionIntent: String] = [:]
    for (index, intent) in TrainingFolderSet.intents.enumerated() {
      let folder = try #require(folders[intent])
      names[intent] = "Message \(index + 1)"
      await source.place(
        [StubSweepSource.message("account", index + 1, mailbox: folder.path[1])],
        in: folder
      )
    }
    let summary = try await sweeper(source).sweep(dryRun: true, limit: 20)
    #expect(summary.failures == 0)
    let saved = try await StateRepository.load(store, StateSlices([.corrections]))
    let intents = Dictionary(
      uniqueKeysWithValues: saved.corrections.map { ($0.subject, $0.intent) }
    )
    for intent in TrainingFolderSet.intents {
      #expect(intents[try #require(names[intent])] == intent)
    }
    #expect(classified.all.isEmpty)
  }

  @Test
  func `takes a placed message's category from the decision that claimed it`() async throws {
    let folders = try await savedTrainingFolders()
    let folder = try #require(folders[.unwantedMarketing])
    let source = StubSweepSource([("account", [])])
    let original = StubSweepSource.message("account", 1)
    var placed = original
    placed.identity.mailbox = folder.path[1]
    await source.place([placed], in: folder)
    try await goLive("account")
    _ = await pipeline(category: .newsletter) { _ in .review }
      .process(original, adapter: source, forceDryRun: false)
    try await sweeper(source).sweep(dryRun: true, limit: 20)
    let rule = try #require(
      try await StateRepository.load(store, StateSlices([.categoryRules])).senderCategoryRules
        .first
    )
    #expect(rule.categories == [.newsletter])
  }

  @Test
  func `reads each empty training folder once and corrects nothing`() async throws {
    let folders = try await savedTrainingFolders()
    let source = StubSweepSource([("account", [])])
    let sweeper = sweeper(source)
    try await sweeper.sweep(dryRun: true, limit: 20)
    for folder in folders.values {
      #expect(await source.folderPageReads[folder.id] == 1)
      let health = try await MailHealthRepository.load(
        store,
        key: MailSweeper.healthKey(for: folder)
      )
      #expect(health?.lastCompletedSweep != nil && health?.nextOffset == 0)
    }
    #expect(try await records().isEmpty)
  }

  @Test
  func `fails closed for a missing training folder and still sweeps the others`() async throws {
    let folders = try await savedTrainingFolders()
    let missing = try #require(folders[.spam]), present = try #require(folders[.phishing])
    let source = StubSweepSource([("account", [])])
    await source.remove(missing)
    await source.place(
      [StubSweepSource.message("account", 1, mailbox: present.path[1])],
      in: present
    )
    let summary = try await sweeper(source).sweep(dryRun: true, limit: 20)
    #expect(summary.failures == 1)
    let health = try await MailHealthRepository.load(
      store,
      key: MailSweeper.healthKey(for: missing)
    )
    #expect(health?.failure != nil)
    #expect(try await records().filter { $0.path == .correction }.count == 1)
  }

  @Test
  func `forgets the claims of a training set when it is turned off`() async throws {
    let folder = try await savedTrainingFolders()[.unwantedSender]!
    let source = StubSweepSource([("account", [])])
    await source.place([StubSweepSource.message("account", 1, mailbox: folder.path[1])], in: folder)
    try await sweeper(source).sweep(dryRun: true, limit: 20)
    #expect(
      try await StateRepository.load(store, StateSlices([.training])).trainingClaims.count == 1
    )
    try await TrainingFolders.setEnabled(false, accountID: "account", source: source, store: store)
    let state = try await StateRepository.load(store, StateSlices([.training]))
    #expect(state.trainingClaims.isEmpty)
    let set = try #require(state.settings.mailOptions.trainingFolders["account"])
    #expect(!set.enabled && set.entries.allSatisfy { !$0.baselineValidated })
  }

  @Test
  func `trains a copy placed in another account's folder and moves it only within that account`()
    async throws
  {
    let folder = try await savedTrainingFolders("other")[.spam]!
    let source = StubSweepSource([("account", []), ("other", [])])
    let original = StubSweepSource.message("account", 1)
    var copy = original
    copy.identity.accountID = "other"
    copy.identity.mailbox = folder.path[1]
    await source.place([copy], in: folder)
    try await goLive("other")
    _ = await pipeline { _ in .inbox }.process(original, adapter: source, forceDryRun: true)
    try await sweeper(source).sweep(dryRun: false, limit: 20)
    let correction = try #require(try await records().first { $0.path == .correction })
    #expect(correction.identity.accountID == "other")
    #expect(correction.originAccountID == "account")
    #expect(await source.actions == [.moveToJunk])
    let example = try #require(
      try await StateRepository.load(store, StateSlices([.corrections])).corrections.first
    )
    #expect(example.isQuotable(inAccount: "account") && !example.isQuotable(inAccount: "other"))
  }

  @Test
  func `reports classifying only while mail not already settled is processed`() async throws {
    let source = StubSweepSource([("account", [StubSweepSource.message("account", 1)])])
    let sweeper = sweeper(source)
    let classifying = Mutex(0)
    let countClassifying: MailSweeper.EventHandler = { event in
      if case .classifying = event { classifying.withLock { $0 += 1 } }
    }
    try await sweeper.sweep(dryRun: true, limit: 20, onEvent: countClassifying)
    #expect(classifying.withLock(\.self) == 1)
    try await sweeper.sweep(dryRun: true, limit: 20, onEvent: countClassifying)
    #expect(classifying.withLock(\.self) == 1)
  }

  /// Sweeps a live Inbox once so SpamWise flags message 1 for Review, then reports its flag cleared or not.
  private func flaggedInbox(clock: TestClock) async throws -> (StubSweepSource, MailSweeper) {
    let source = StubSweepSource([("account", [StubSweepSource.message("account", 1)])])
    try await goLive("account")
    let sweeper = sweeper(source, clock: clock) { _ in .review }
    await source.report(
      [InboxMessageState(messageID: "account-1@example.org", isRead: false, flagIndex: 1)],
      for: "account"
    )
    try await sweeper.sweep(dryRun: false, limit: 20)
    #expect(await source.actions == [.orangeFlag])
    return (source, sweeper)
  }

  private func clearedFlag(_ messageID: String = "account-1@example.org") -> InboxMessageState {
    InboxMessageState(messageID: messageID, isRead: true, flagIndex: -1)
  }

  @Test
  func `counts a cleared Review flag on mail still in the Inbox as Good without a rule`()
    async throws
  {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    await source.report([clearedFlag()], for: "account")
    clock.advance(by: MailSweeper.flagCheckInterval + 1)
    try await sweeper.sweep(dryRun: false, limit: 20)
    let correction = try #require(try await records().first { $0.path == .correction })
    #expect(correction.decision.reason == .reviewFlagCleared)
    #expect(correction.decision.label == .inbox && correction.outcome == .noAction)
    let state = try await StateRepository.load(store)
    #expect(state.rules.isEmpty)
    #expect(state.corrections.map(\.label) == [.inbox])
    #expect(state.reviewedLabels.map(\.label) == [.inbox])
    #expect(await source.actions == [.orangeFlag])
    #expect(await source.recordsOrangeFlag(on: correction.identity) == false)
    #expect(await source.trashLookups.isEmpty)
  }

  @Test
  func `counts a Review-flagged message deleted to Trash as Good without a rule`() async throws {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    await source.moveToTrash(StubSweepSource.message("account", 1))
    await source.report([], for: "account")
    clock.advance(by: MailSweeper.flagCheckInterval + 1)
    try await sweeper.sweep(dryRun: false, limit: 20)
    let correction = try #require(try await records().first { $0.path == .correction })
    #expect(correction.decision.reason == .reviewMessageDeleted)
    #expect(correction.decision.label == .inbox && correction.outcome == .noAction)
    let state = try await StateRepository.load(store)
    #expect(state.rules.isEmpty)
    #expect(state.corrections.map(\.label) == [.inbox])
    #expect(await source.actions == [.orangeFlag])
    #expect(await source.recordsOrangeFlag(on: correction.identity) == false)
  }

  @Test
  func `ignores mail in Trash whose orange flag SpamWise didn't set`() async throws {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    await source.moveToTrash(StubSweepSource.message("account", 1))
    await source.report([], for: "account")
    await source.forgetOrangeFlags()
    clock.advance(by: MailSweeper.flagCheckInterval + 1)
    try await sweeper.sweep(dryRun: false, limit: 20)
    #expect(try await records().allSatisfy { $0.path != .correction })
  }

  @Test(arguments: [false, true])
  func `ignores a flag on mail that left the Inbox or that SpamWise didn't set`(
    leftInbox: Bool
  ) async throws {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    if leftInbox {
      await source.report([], for: "account")
    } else {
      await source.report([clearedFlag()], for: "account")
      await source.forgetOrangeFlags()
    }
    clock.advance(by: MailSweeper.flagCheckInterval + 1)
    try await sweeper.sweep(dryRun: false, limit: 20)
    #expect(try await records().allSatisfy { $0.path != .correction })
  }

  @Test
  func `counts no Good from a Message-ID that a flagged and an unflagged message share`()
    async throws
  {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    let flagged = InboxMessageState(
      messageID: "account-1@example.org",
      isRead: false,
      flagIndex: 1
    )
    await source.report([flagged, clearedFlag()], for: "account")
    clock.advance(by: MailSweeper.flagCheckInterval + 1)
    try await sweeper.sweep(dryRun: false, limit: 20)
    #expect(try await records().allSatisfy { $0.path != .correction })
  }

  @Test
  func `counts no Good when the record's own message isn't the one in the Inbox`() async throws {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    await source.report([clearedFlag()], for: "account")
    await source.moveOut(StubSweepSource.message("account", 1))
    clock.advance(by: MailSweeper.flagCheckInterval + 1)
    try await sweeper.sweep(dryRun: false, limit: 20)
    #expect(try await records().allSatisfy { $0.path != .correction })
  }

  @Test
  func `promotes no candidate whose Message-ID two messages share`() async throws {
    let clock = TestClock()
    let envelope = StubSweepSource.message("account", 1)
    let message = try MIMEParser().parse(envelope.raw)
    try await StateRepository.update(store, loading: StateSlices([.learning, .goodCandidates])) {
      state in
      for index in 0..<8 {
        let other = try MIMEParser().parse(StubSweepSource.message("account", 10 + index).raw)
        state.learning.recordCorrection(
          message: other,
          evidence: .init(message: other),
          label: index.isMultiple(of: 2) ? .junk : .inbox
        )
      }
      state.goodCandidates.add(
        message: message,
        evidence: .init(message: message),
        identity: envelope.identity,
        learning: state.learning,
        date: clock.now
      )
    }
    let source = StubSweepSource([("account", [])])
    let copy = InboxMessageState(messageID: "account-1@example.org", isRead: true, flagIndex: -1)
    await source.report([copy, copy], for: "account")
    clock.advance(by: 14 * 86_400 + 3600)
    try await sweeper(source, clock: clock) { _ in .inbox }.sweep(dryRun: false, limit: 20)
    let saved = try await StateRepository.load(store, StateSlices([.learning, .goodCandidates]))
    #expect(!saved.learning.samples.contains { $0.provenance == .weakGood })
    #expect(saved.goodCandidates.entries.count == 1)
  }

  @Test
  func `reads Inbox flags no more often than hourly, and not at all without candidates`()
    async throws
  {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    let initial = await source.stateReads.count
    clock.advance(by: MailSweeper.flagCheckInterval / 2)
    try await sweeper.sweep(dryRun: false, limit: 20)
    #expect(await source.stateReads.count == initial)
    clock.advance(by: MailSweeper.flagCheckInterval)
    try await sweeper.sweep(dryRun: false, limit: 20)
    #expect(await source.stateReads.count == initial + 1)
    let idle = StubSweepSource([("quiet", [])])
    await idle.report([], for: "quiet")
    try await self.sweeper(idle, clock: clock) { _ in .inbox }.sweep(dryRun: false, limit: 20)
    #expect(await idle.stateReads.isEmpty)
  }

  @Test(arguments: [
    (isRead: true, inInbox: true, promoted: true), (false, true, false), (true, false, false)
  ])
  func `promotes a candidate to a weak Good sample once it was read and kept for 14 days`(
    isRead: Bool,
    inInbox: Bool,
    promoted: Bool
  ) async throws {
    let clock = TestClock()
    let envelope = StubSweepSource.message("account", 1)
    let message = try MIMEParser().parse(envelope.raw)
    let arrival = clock.now
    try await StateRepository.update(store, loading: StateSlices([.learning, .goodCandidates])) {
      state in
      for index in 0..<8 {
        let other = try MIMEParser().parse(StubSweepSource.message("account", 10 + index).raw)
        state.learning.recordCorrection(
          message: other,
          evidence: .init(message: other),
          label: index.isMultiple(of: 2) ? .junk : .inbox
        )
      }
      state.goodCandidates.add(
        message: message,
        evidence: .init(message: message),
        identity: envelope.identity,
        learning: state.learning,
        date: arrival
      )
    }
    let source = StubSweepSource([("account", [])])
    await source.report(
      inInbox
        ? [InboxMessageState(messageID: "<account-1@example.org>", isRead: isRead, flagIndex: -1)]
        : [],
      for: "account"
    )
    clock.advance(by: 14 * 86_400 + 3600)
    try await sweeper(source, clock: clock) { _ in .inbox }.sweep(dryRun: false, limit: 20)
    let learning = try await StateRepository.load(
      store,
      StateSlices([.learning, .goodCandidates, .corrections])
    )
    #expect(learning.learning.samples.contains { $0.provenance == .weakGood } == promoted)
    #expect(learning.goodCandidates.entries.isEmpty == promoted)
    #expect(learning.corrections.isEmpty)
  }

  @Test
  func `checks every training folder for mail again before turning training on`() async throws {
    let folders = try await savedTrainingFolders(enabled: false)
    let folder = try #require(folders[.phishing])
    let source = StubSweepSource([("account", [])])
    await source.place([StubSweepSource.message("account", 1, mailbox: folder.path[1])], in: folder)
    await #expect(throws: TrainingFolderError.notEmpty(folder: folder.displayName)) {
      try await TrainingFolders.setEnabled(
        true,
        accountID: "account",
        source: source,
        store: store
      )
    }
    #expect(
      try await StateRepository.load(store).settings.mailOptions.trainingFolders["account"]?.enabled
        == false
    )
    await source.place([], in: folder)
    try await TrainingFolders.setEnabled(true, accountID: "account", source: source, store: store)
  }

  @Test(arguments: [true, false])
  func `takes a copy's category from the original account's decision, claimed or not`(
    claimed: Bool
  ) async throws {
    let folder = try #require(try await savedTrainingFolders("other")[.unwantedMarketing])
    let source = StubSweepSource([("account", []), ("other", [])])
    let original = StubSweepSource.message("account", 1)
    var copy = original
    copy.identity.accountID = "other"
    copy.identity.mailbox = folder.path[1]
    await source.place([copy], in: folder)
    if claimed { try await goLive("account") }
    _ = await pipeline(category: .newsletter) { _ in .review }
      .process(original, adapter: source, forceDryRun: !claimed)
    try await sweeper(source).sweep(dryRun: true, limit: 20)
    let rule = try #require(
      try await StateRepository.load(store, StateSlices([.categoryRules])).senderCategoryRules.first
    )
    #expect(rule.categories == [.newsletter])
  }

  /// Remembers `envelope`'s message as a candidate at `date`, after enough explicit samples that a weak one fits.
  private func rememberCandidate(_ envelope: MailEnvelope, at date: Date) async throws {
    let message = try MIMEParser().parse(envelope.raw)
    try await StateRepository.update(store, loading: StateSlices([.learning, .goodCandidates])) {
      state in
      for index in 0..<8 {
        let other = try MIMEParser().parse(StubSweepSource.message("account", 10 + index).raw)
        state.learning.recordCorrection(
          message: other,
          evidence: .init(message: other),
          label: index.isMultiple(of: 2) ? .junk : .inbox
        )
      }
      state.goodCandidates.add(
        message: message,
        evidence: .init(message: message),
        identity: envelope.identity,
        learning: state.learning,
        date: date
      )
    }
  }

  @Test
  func `promotes a candidate classified long after its message arrived`() async throws {
    let clock = TestClock()
    let arrived = clock.now.addingTimeInterval(-15 * 86_400)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
    let raw = Data(
      "From: person@example.org\r\nSubject: Late\r\nMessage-ID: <late@example.org>\r\nDate: \(formatter.string(from: arrived))\r\n\r\nHello"
        .utf8
    )
    let envelope = MailEnvelope(
      identity: .init(
        accountID: "account",
        messageID: "<late@example.org>",
        localID: 1,
        mailbox: "Inbox",
        contentHash: stableHash(raw)
      ),
      raw: raw
    )
    try await rememberCandidate(envelope, at: clock.now)
    let source = StubSweepSource([("account", [])])
    await source.report(
      [InboxMessageState(messageID: "late@example.org", isRead: true, flagIndex: -1)],
      for: "account"
    )
    clock.advance(by: 3600)
    try await sweeper(source, clock: clock) { _ in .inbox }.sweep(dryRun: false, limit: 20)
    let saved = try await StateRepository.load(store, StateSlices([.learning, .goodCandidates]))
    #expect(saved.learning.samples.contains { $0.provenance == .weakGood })
    #expect(saved.goodCandidates.entries.isEmpty)
  }

  @Test
  func `reads each received-date window from where the previous pass ended`() async throws {
    let clock = TestClock()
    let envelope = StubSweepSource.message("account", 1)
    try await rememberCandidate(envelope, at: clock.now)
    let source = StubSweepSource([("account", [])])
    await source.report(
      [InboxMessageState(messageID: "account-1@example.org", isRead: false, flagIndex: -1)],
      for: "account"
    )
    let sweeper = sweeper(source, clock: clock) { _ in .inbox }
    clock.advance(by: 14 * 86_400 + 3600)
    try await sweeper.sweep(dryRun: false, limit: 20)
    clock.advance(by: 30 * 3600)
    try await sweeper.sweep(dryRun: false, limit: 20)
    let windows = await source.stateWindows
    #expect(windows.count == 2)
    #expect(windows[1].since == windows[0].before)
    #expect(windows[1].before == windows[0].before?.addingTimeInterval(30 * 3600))
  }

  @Test
  func `leaves the user's latest correction undo in force when a cleared flag is counted`()
    async throws
  {
    let clock = TestClock()
    let (source, sweeper) = try await flaggedInbox(clock: clock)
    _ = try await pipeline { _ in .inbox }.correct(
      envelope: StubSweepSource.message("account", 2),
      intent: .good,
      adapter: source
    )
    let before = try await StateRepository.load(store)
    #expect(try #require(before.correctionUndo).isAvailable(in: before))
    await source.report([clearedFlag()], for: "account")
    clock.advance(by: MailSweeper.flagCheckInterval + 1)
    try await sweeper.sweep(dryRun: false, limit: 20)
    let after = try await StateRepository.load(store)
    #expect(after.records.contains { $0.decision.reason == .reviewFlagCleared })
    #expect(after.correctionUndo == before.correctionUndo)
    #expect(after.revision == before.revision)
    #expect(try #require(after.correctionUndo).isAvailable(in: after))
  }

  @Test
  func `reaches folder mail that moved up into positions the previous page emptied`()
    async throws
  {
    let folder = MailFolder(accountID: "account", path: ["Newsletters"])
    try await filterLive(folder)
    let source = StubSweepSource([("account", [])])
    await source.place(
      (1...6).map { StubSweepSource.message("account", $0, mailbox: folder.path[0]) },
      in: folder
    )
    let junk: Set = ["Message 3", "Message 4"]
    let sweeper = sweeper(source) { junk.contains($0) ? .junk : .inbox }

    for _ in 1...3 { try await sweeper.sweep(dryRun: false, limit: 2) }
    #expect(classified.all == (1...6).map { "Message \($0)" })
    #expect(await source.actions == [.moveToJunk, .moveToJunk])
  }

  @Test
  func `previews the advertised total across accounts and reuses unchanged previews`()
    async throws
  {
    let source = StubSweepSource([
      ("first", (1...15).reversed().map { StubSweepSource.message("first", $0) }),
      ("second", (1...15).reversed().map { StubSweepSource.message("second", $0) })
    ])
    let sweeper = sweeper(source, label: .junk)

    let preview = try await sweeper.previewRecent(total: 20)
    #expect(preview.records.count == 20)
    #expect(preview.records.prefix(2).map(\.identity.accountID) == ["first", "second"])
    #expect(preview.records.allSatisfy { $0.outcome == .dryRun })
    let recorded = try await records().count

    let repeated = try await sweeper.previewRecent(total: 20)
    #expect(repeated.records.map(\.id) == preview.records.map(\.id))
    #expect(classified.all.count == 20)
    #expect(try await records().count == recorded)
    #expect(await source.actions.isEmpty)
  }

  @Test
  func `shrinks a timed-out page and then skips a backfill position that keeps stalling`() {
    var health = MailScanHealth(accountName: "account")
    health.complete(through: 40, visited: 40, total: 100)
    let stalled = InboxTraversal(end: 40, total: 100, stalledOffset: 40)
    var limits: [Int] = []
    for _ in 1..<MailScanHealth.skippingTimeouts {
      health.recordStall(stalled, coverage: .init(), failure: "timed out")
      limits.append(health.pageLimit(for: 20))
    }
    #expect(limits == [10, 5, 2, 1, 1])
    #expect(health.nextOffset == 40 && health.isStalled)
    health.recordStall(stalled, coverage: .init(), failure: "timed out")
    #expect(health.nextOffset == 41)
    #expect(health.unavailableInSweep == 1)
    #expect(health.pageLimit(for: 20) == 20)
  }
}
