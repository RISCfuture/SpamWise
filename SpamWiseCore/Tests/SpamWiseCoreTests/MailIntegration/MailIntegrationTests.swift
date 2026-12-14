import Foundation
import Testing
import SpamWiseCore
@testable import MailIntegration

private func notAttemptedCause(_ error: ActionNotAttempted?) -> IntegrationError? {
  error?.cause as? IntegrationError
}

@Test
func `refuses unscoped identities and unverifiable moves before contacting Mail`() async {
  let runner = StubAppleEvents([:])
  let adapter = AppleMailAdapter(runner: runner)
  let unscoped = await #expect(throws: ActionNotAttempted.self) {
    try await adapter.perform(.orangeFlag, for: .init(accountID: nil, contentHash: "x"))
  }
  #expect(notAttemptedCause(unscoped) == .accountUnresolved)
  let unverifiable = await #expect(throws: ActionNotAttempted.self) {
    try await adapter.perform(.moveToJunk, for: MailReply.identity(messageID: nil))
  }
  #expect(notAttemptedCause(unverifiable) == .missingMessageID)
  #expect(await runner.requests.isEmpty)
}

@Test
func `refuses an automatic action once the message has left its recorded mailbox`()
  async throws
{
  let runner = StubAppleEvents([.findMessages: [MailReply.found()]])
  let error = await #expect(throws: ActionNotAttempted.self) {
    try await AppleMailAdapter(runner: runner).perform(.moveToJunk, for: MailReply.identity())
  }
  #expect(notAttemptedCause(error) == .messageMoved)
  #expect(await runner.searchedMailboxes == ["Inbox"])
  #expect(await runner.appliedCount == 0)
}

@Test
func `clears only an orange flag SpamWise set`() async throws {
  let userFlagged = MailReply.message(localID: 1)
  let flagged = MailReply.message(localID: 2, source: "From: a@example.org\r\n\r\nReview")
  let runner = StubAppleEvents([
    .findMessages: [MailReply.found(userFlagged), MailReply.found(flagged)],
    .applyAction: [.string(MailScripts.alreadyAnnotated), MailReply.applied]
  ])
  let store = try testStore()
  let adapter = AppleMailAdapter(runner: runner, reviewMarks: store)
  let kept = MailReply.identity()
  #expect(try await adapter.perform(.orangeFlag, for: kept).confirmed)
  #expect(try await adapter.performCorrection(.clearOrangeFlag, for: kept).confirmed)
  #expect(await runner.appliedCount == 1)
  let set = MailReply.identity(localID: 2, source: "From: a@example.org\r\n\r\nReview")
  #expect(try await adapter.perform(.orangeFlag, for: set).confirmed)
  #expect(try await adapter.performCorrection(.clearOrangeFlag, for: set).confirmed)
  let commands = await runner.requests.compactMap { request -> MailCommand? in
    if case .apply(let command, _) = request { command } else { nil }
  }
  #expect(commands == [.orangeFlag, .orangeFlag, .clearOrangeFlag])
  try await store.update("apple-mail-review-marks-v1", default: [Int]()) { $0 = [1] }
  await #expect(throws: ActionNotAttempted.self) {
    try await adapter.performCorrection(.clearOrangeFlag, for: set)
  }
  #expect(await runner.appliedCount == 3)
}

@Test(arguments: [(true, true), (true, false), (false, true)])
func `settles a Review flag Mail didn't confirm by reading the message`(
  answered: Bool,
  shown: Bool
) async throws {
  let store = try testStore()
  try await StateRepository.update(store) { state in
    state.settings.dryRun = false
    state.settings.validatedAccounts = ["account"]
  }
  let runner = StubAppleEvents(
    [
      .findMessages: [MailReply.found(MailReply.message())],
      .applyAction: [.boolean(false), MailReply.applied],
      .reviewState: [.boolean(false), .boolean(shown)]
    ],
    delays: answered ? [:] : [.applyAction: .seconds(10)]
  )
  let adapter = AppleMailAdapter(
    runner: runner,
    callTimeLimit: answered ? .seconds(30) : .milliseconds(50),
    // A change that will show is awaited however slow the machine is; one that won't waits
    // out a short window.
    moveSettlingTime: shown ? .seconds(60) : .milliseconds(200),
    observationInterval: .zero,
    reviewMarks: store
  )
  let pipeline = Pipeline(
    store: store,
    classifier: MockClassifier(verdict: .init(label: .review, confidence: 60, reason: "unsure"))
  )
  let message = MailEnvelope(identity: MailReply.identity(), raw: Data(MailReply.probeSource.utf8))
  let flagged = await pipeline.process(message, adapter: adapter)
  #expect(flagged.outcome == (shown ? .applied : .requested))
  #expect((flagged.actionError == nil) == shown)
  #expect(await runner.appliedCount == 1)
  _ = try await adapter.performCorrection(.clearOrangeFlag, for: flagged.identity)
  #expect(await runner.appliedCount == (answered && shown ? 2 : 1))
}

@Test
func `corrects a message wherever it has moved within its account`() async throws {
  let receipts = MailReply.message(mailbox: "Receipts", localID: 7)
  let runner = StubAppleEvents([
    .findMessages: [MailReply.found(), MailReply.found(receipts)],
    .applyAction: [MailReply.applied],
    .observeMessages: [MailReply.found(MailReply.message(mailbox: "Junk", localID: 8))]
  ])
  let adapter = AppleMailAdapter(runner: runner, observationInterval: .zero)
  let receipt = try await adapter.performCorrection(.moveToJunk, for: MailReply.identity())
  #expect(await runner.searchedMailboxes == ["Inbox", nil])
  #expect(await runner.moves.map(\.mailbox) == ["Receipts"])
  #expect(receipt.confirmed)
  #expect(receipt.updatedIdentity?.mailbox == "Junk")
  #expect(receipt.updatedIdentity?.localID == 8)
}

@Test(arguments: [true, false])
func `verifies a corrected move of mail without a Message-ID by size and content`(
  arrives: Bool
) async throws {
  let lookalike = MailReply.message(
    mailbox: "Junk",
    localID: 9,
    messageID: "",
    source: "From: other@example.org\r\n\r\nSame size, other text"
  )
  let moved = MailReply.message(mailbox: "Junk", localID: 8, messageID: "")
  let runner = StubAppleEvents([
    .findMessages: [MailReply.found(MailReply.message(messageID: ""))],
    .applyAction: [MailReply.applied],
    .observeMessages: [arrives ? MailReply.found(lookalike, moved) : MailReply.found(lookalike)]
  ])
  let adapter = AppleMailAdapter(
    runner: runner,
    moveSettlingTime: arrives ? AppleMailAdapter.defaultMoveSettlingTime : .milliseconds(100),
    observationInterval: .zero
  )
  let receipt = try await adapter.performCorrection(
    .moveToJunk,
    for: MailReply.identity(messageID: nil)
  )
  #expect(receipt.confirmed == arrives)
  #expect(receipt.updatedIdentity?.localID == (arrives ? 8 : nil))
  let observation = MailRequest.observe(
    accountID: "account",
    role: .junk,
    messageID: nil,
    byteCount: MailReply.probeSource.utf8.count
  )
  #expect(await runner.requests.contains(observation))
}

@Test
func `runs corrections and lookups interactively and automatic actions in the background`()
  async throws
{
  let runner = StubAppleEvents([
    .findMessages: [MailReply.found(MailReply.message())], .applyAction: [MailReply.applied]
  ])
  let adapter = AppleMailAdapter(runner: runner)
  _ = try await adapter.perform(.orangeFlag, for: MailReply.identity())
  _ = try await adapter.markReadInJunk(MailReply.identity())
  #expect(Set(await runner.lanes) == [.background])
  let automatic = await runner.lanes.count
  _ = try await adapter.lookup(MailReply.identity())
  _ = try await adapter.performCorrection(.orangeFlag, for: MailReply.identity())
  _ = try await adapter.markCorrectionReadInJunk(MailReply.identity())
  _ = try await adapter.clearJunkMarkInInbox(MailReply.identity())
  #expect(await runner.lanes.dropFirst(automatic).allSatisfy { $0 == .interactive })
}

@Test
func `runs an interactive call while a background call is still running`() async throws {
  let source = """
    on slow()
        delay 4
        return 1
    end slow
    on quick()
        return 2
    end quick
    """
  let background = AppleScriptExecutor(lane: .background, source: source)
  let interactive = AppleScriptExecutor(lane: .interactive, source: source)
  _ = try await interactive.call("quick", [])
  let slow = Task { try await background.call("slow", []) }
  try await Task.sleep(for: .seconds(1))
  let clock = ContinuousClock(), start = clock.now
  #expect(try await interactive.call("quick", []) == .integer(2))
  #expect(clock.now - start < .seconds(2))
  #expect(try await slow.value == .integer(1))
}

@Test
func `resolves duplicate Message-IDs by content and local ID`() throws {
  let identity = MailReply.identity(localID: 2)
  let other = try MailRow(MailReply.message(localID: 1, source: "From: a@example.org\n\nOther"))
  let first = try MailRow(MailReply.message(localID: 2))
  let second = try MailRow(MailReply.message(localID: 3))
  #expect(try AppleMailAdapter.select(identity, from: [other, second])?.location.localID == 3)
  #expect(try AppleMailAdapter.select(identity, from: [first, second])?.location.localID == 2)
  #expect(throws: IntegrationError.ambiguous) {
    try AppleMailAdapter.select(MailReply.identity(localID: nil), from: [first, second])
  }
  #expect(throws: IntegrationError.staleMessage) {
    try AppleMailAdapter.select(identity, from: [other])
  }
  let oversized = try MailRow(MailReply.message(localID: 4, source: nil))
  #expect(throws: IntegrationError.messageTooLarge) {
    try AppleMailAdapter.select(identity, from: [other, oversized])
  }
  #expect(try AppleMailAdapter.select(identity, from: []) == nil)
}

@Test
func `reports a move as unconfirmed when its observation is cancelled`() async throws {
  let unobserved = StubAppleEvents([
    .findMessages: [MailReply.found(MailReply.message())],
    .applyAction: [MailReply.applied],
    .observeMessages: [MailReply.found()]
  ])
  let polling = Task {
    try await AppleMailAdapter(runner: unobserved, observationInterval: .milliseconds(5))
      .perform(.moveToJunk, for: MailReply.identity())
  }
  while await unobserved.appliedCount == 0 { await Task.yield() }
  polling.cancel()
  #expect(try await polling.value.confirmed == false)
}

@Test
func `reports a move that exceeds the call time limit as unconfirmed`() async throws {
  let slowMove = StubAppleEvents(
    [.findMessages: [MailReply.found(MailReply.message())], .applyAction: [MailReply.applied]],
    delays: [.applyAction: .seconds(10)]
  )
  let limited = AppleMailAdapter(runner: slowMove, callTimeLimit: .milliseconds(50))
  #expect(try await limited.perform(.moveToJunk, for: MailReply.identity()).confirmed == false)
}

@Test
func `times out a lookup that exceeds the call time limit`() async {
  let slowRead = StubAppleEvents(
    [.findMessages: [MailReply.found(MailReply.message())]],
    delays: [.findMessages: .seconds(10)]
  )
  await #expect(throws: IntegrationError.timedOut) {
    try await AppleMailAdapter(runner: slowRead, callTimeLimit: .milliseconds(50))
      .lookup(MailReply.identity())
  }
}

@Test
func `stops the disposable probe when its first move does not settle`() async throws {
  let inbox = MailReply.message()
  let unstable = StubAppleEvents([
    .selectedRows: [MailReply.selection(inbox)],
    .findMessages: [MailReply.found(inbox)],
    .applyAction: [MailReply.applied],
    .observeMessages: [MailReply.found(inbox), MailReply.found()]
  ])
  let probe = AppleMailAdapter(
    runner: unstable,
    moveSettlingTime: .milliseconds(50),
    observationInterval: .zero
  )
  await #expect(throws: IntegrationError.actionUnconfirmed) {
    try await probe.testDisposableMessage()
  }
  #expect(await unstable.moves.count == 1)
}

@Test
func `refuses to probe a selected message that is not a probe`() async {
  let ordinary = MailReply.selection(MailReply.message(source: "From: a@example.org\r\n\r\nMail"))
  let runner = StubAppleEvents([.selectedRows: [ordinary]])
  await #expect(throws: IntegrationError.notProbeMessage) {
    try await AppleMailAdapter(runner: runner).testDisposableMessage()
  }
  #expect(await runner.appliedCount == 0)
}

@Test
func `moves the disposable probe to Junk and back after each move settles`() async throws {
  let inbox = MailReply.message(), junk = MailReply.message(mailbox: "Junk", localID: 2)
  let restored = MailReply.message(localID: 3)
  let settled = StubAppleEvents(
    [
      .selectedRows: [MailReply.selection(inbox)],
      .findMessages: [MailReply.found(inbox), MailReply.found(junk), MailReply.found(restored)],
      .applyAction: [MailReply.applied]
    ],
    observations: [
      .inbox: [MailReply.found(inbox), MailReply.found(restored)], .junk: [MailReply.found(junk)]
    ]
  )
  let window = Duration.milliseconds(40)
  let adapter = AppleMailAdapter(
    runner: settled,
    moveSettlingTime: window,
    observationInterval: .milliseconds(5)
  )
  let clock = ContinuousClock(), start = clock.now
  #expect(try await adapter.testDisposableMessage() == "account")
  #expect(clock.now - start >= window * 2)
  #expect(await settled.moves.map(\.mailbox) == ["Inbox", "Junk"])
  #expect(await settled.searchedMailboxes == ["Inbox", "Junk", "Inbox"])
}

@Test
func `rejects a disposable probe whose move reverts before the settling window ends`()
  async throws
{
  let inbox = MailReply.message(), junk = MailReply.message(mailbox: "Junk", localID: 2)
  let reverting = StubAppleEvents(
    [
      .selectedRows: [MailReply.selection(inbox)],
      .findMessages: [MailReply.found(inbox)],
      .applyAction: [MailReply.applied]
    ],
    observations: [
      .inbox: [MailReply.found(inbox)],
      .junk: [MailReply.found(junk), MailReply.found(junk), MailReply.found()]
    ]
  )
  let probe = AppleMailAdapter(
    runner: reverting,
    moveSettlingTime: .seconds(10),
    observationInterval: .milliseconds(5)
  )
  await #expect(throws: IntegrationError.actionUnconfirmed) {
    try await probe.testDisposableMessage()
  }
  #expect(await reverting.moves.count == 1)
}

/**
 A pipeline that has just moved a message to Junk, automatically or through the user's Mark Junk
 correction, whose recheck finds it gone when `reverted`. Mail later shows the message in Inbox as
 ``returned``; searches for it after the move answer `laterFinds` in turn.
 */
private struct SettlingJunkMove {
  /// Longer than a loaded machine takes to classify and move the message, so the move is
  /// reported before its recheck is due.
  static let window = Duration.seconds(30)

  static let returned = MailEnvelope(
    identity: MailReply.identity(localID: 3),
    raw: Data(MailReply.probeSource.utf8)
  )

  let store: Store, runner: StubAppleEvents, adapter: AppleMailAdapter, pipeline: Pipeline
  let record: DecisionRecord, elapsed: Duration

  init(reverted: Bool, byCorrection: Bool = false, laterFinds: [ScriptValue] = []) async throws {
    store = try testStore()
    try await StateRepository.update(store) { state in
      state.settings.dryRun = byCorrection
      state.settings.validatedAccounts = ["account"]
    }
    let junk = MailReply.found(MailReply.message(mailbox: "Junk", localID: 2))
    runner = StubAppleEvents(
      [
        .findMessages: [MailReply.found(MailReply.message())] + laterFinds,
        .applyAction: [MailReply.applied]
      ],
      observations: [
        .junk: [junk, junk] + (reverted ? [MailReply.found()] : []),
        .inbox: [MailReply.found(MailReply.message(localID: 3))]
      ]
    )
    adapter = AppleMailAdapter(
      runner: runner,
      moveSettlingTime: Self.window,
      observationInterval: .milliseconds(1)
    )
    pipeline = Pipeline(store: store, classifier: junkClassifier)
    let message = MailEnvelope(
      identity: MailReply.identity(),
      raw: Data(MailReply.probeSource.utf8)
    )
    let clock = ContinuousClock()
    var start = clock.now, moved = await pipeline.process(message, adapter: adapter)
    if byCorrection {
      try await StateRepository.update(store) { $0.settings.dryRun = false }
      start = clock.now
      moved = try await pipeline.correct(
        recordID: moved.id,
        intent: .unwantedSender,
        adapter: adapter
      )
    }
    (record, elapsed) = (moved, clock.now - start)
  }

  /// Corrects ``returned`` through `pipeline`, or a relaunched one sharing the store.
  func correctReturned(relaunched: Bool = false) async -> [DecisionRecord] {
    let pipeline = relaunched ? Pipeline(store: store, classifier: junkClassifier) : pipeline
    return await pipeline.correctMailReturnedFromJunk([Self.returned], adapter: adapter)
  }

  func settledOutcome() async throws -> ActionOutcome? {
    await pipeline.settleMoves()
    let saved = try await StateRepository.load(store, StateSlices(records: .only([record.id])))
    return saved.records.first?.outcome
  }
}

@Test(arguments: [false, true], [false, true])
func `rechecks a move once the settling window ends`(reverted: Bool, byCorrection: Bool)
  async throws
{
  let move = try await SettlingJunkMove(reverted: reverted, byCorrection: byCorrection)
  #expect(move.record.path == (byCorrection ? .correction : .model))
  #expect(move.elapsed < SettlingJunkMove.window)
  #expect(move.record.outcome == .applied)
  #expect(try await move.settledOutcome() == (reverted ? .requested : .applied))
}

@Test
func `treats Apple Mail rescued after a settled Junk move as an implicit Good correction`()
  async throws
{
  let move = try await SettlingJunkMove(reverted: false)
  #expect(await move.correctReturned().isEmpty)
  #expect(await move.correctReturned(relaunched: true).isEmpty)
  #expect(try await move.settledOutcome() == .applied)
  #expect(await move.correctReturned().map(\.decision.label) == [.inbox])
  let rules = try await StateRepository.load(move.store).rules
  #expect(rules.contains { $0.value == "probe@example.org" && $0.disposition == .allow })
  #expect(await move.correctReturned().isEmpty)
}

@Test
func `leaves mail that left Inbox again in place when learning its rescue`() async throws {
  let rejunked = MailReply.found(MailReply.message(mailbox: "Junk", localID: 4))
  let move = try await SettlingJunkMove(reverted: false, laterFinds: [MailReply.found(), rejunked])
  #expect(try await move.settledOutcome() == .applied)
  let correction = try #require(await move.correctReturned().first)
  #expect(correction.outcome == .failed)
  #expect(await move.runner.moves.count == 1)
}

@Test
func `keeps an automatic move applied when a correction moves the message before the recheck`()
  async throws
{
  let move = try await SettlingJunkMove(reverted: true)
  _ = try await move.pipeline.correct(recordID: move.record.id, intent: .good)
  #expect(try await move.settledOutcome() == .applied)
}

@Test
@MainActor
func `invokes compiled handlers with typed arguments and private error numbers`() throws {
  let library = try AppleScriptLibrary(
    source: """
      on echovalues(a, b, c)
          return {a, b, c}
      end echovalues
      on fail(n)
          error "Failed" number n
      end fail
      on unary()
          return true
      end unary
      """
  )
  #expect(try library.call("unary", []) == .boolean(true))
  #expect(
    try library.call("echovalues", [.string("Quot\"ed"), .list([.integer(5)]), .boolean(false)])
      == .list([.string("Quot\"ed"), .list([.integer(5)]), .boolean(false)])
  )
  for failure in MailScriptError.allCases {
    let error = try #require(throws: AppleScriptFailure.self) {
      try library.call("fail", [.integer(failure.rawValue)])
    }
    #expect(error.number == failure.rawValue)
    #expect(error.integrationError == failure.integrationError)
  }
  _ = try AppleScriptLibrary(source: MailScripts.library)
}

@Test
@MainActor
func `resolves account Junk alongside local mailboxes without an account`() throws {
  let source =
    MailScripts.library.replacingOccurrences(
      of: "set candidates to mailboxes of junk mailbox",
      with: "set candidates to my fixtureBoxes()"
    ) + """

      on fixtureBoxes()
          using terms from application "Mail"
              return {{name:"Junk"}, {name:"Junk", account:missing value}, ¬
                  {name:"Junk", account:{id:"other-account"}}, ¬
                  {name:"Account Junk", account:{id:"account"}}}
          end using terms from
      end fixtureBoxes
      on scopedJunk()
          set boxes to my roleBoxes("junk", "account")
          return {count of boxes, name of item 1 of boxes}
      end scopedJunk
      """
  let library = try AppleScriptLibrary(source: source)
  #expect(try library.call("scopedjunk", []) == .list([.integer(1), .string("Account Junk")]))
}

@Test
@MainActor
func `resolves an account's own Trash among the mailboxes Mail deletes to`() throws {
  let source =
    MailScripts.library.replacingOccurrences(
      of: "set candidates to mailboxes of trash mailbox",
      with: "set candidates to my fixtureBoxes()"
    ) + """

      on fixtureBoxes()
          using terms from application "Mail"
              return {{name:"Deleted Messages", account:missing value}, ¬
                  {name:"Trash", account:{id:"other-account"}}, ¬
                  {name:"Deleted Messages", account:{id:"account"}}}
          end using terms from
      end fixtureBoxes
      on scopedTrash()
          set boxes to my roleBoxes("trash", "account")
          return {count of boxes, name of item 1 of boxes}
      end scopedTrash
      """
  let library = try AppleScriptLibrary(source: source)
  #expect(
    try library.call("scopedtrash", []) == .list([.integer(1), .string("Deleted Messages")])
  )
}

@Test
@MainActor
func `leaves mail that Mail marks as junk out of a Trash observation`() throws {
  let source =
    MailScripts.library + """

      on fixtureHits()
          using terms from application "Mail"
              return {{message id:"junked", junk mail status:true}, ¬
                  {message id:"deleted", junk mail status:false}}
          end using terms from
      end fixtureHits
      on keptIDs()
          set kept to {}
          using terms from application "Mail"
              repeat with m in my withoutJunkMark(my fixtureHits())
                  set end of kept to message id of m
              end repeat
          end using terms from
          return kept
      end keptIDs
      """
  let library = try AppleScriptLibrary(source: source)
  #expect(try library.call("keptids", []) == .list([.string("deleted")]))
}

@Test
func `reads a deleted message's Trash copy in the request that finds it`() async throws {
  let trashed = MailReply.message(mailbox: "Deleted Messages", localID: 9)
  let runner = StubAppleEvents([:], observations: [.trash: [MailReply.found(trashed)]])
  let copy = try await AppleMailAdapter(runner: runner).trashedCopy(of: MailReply.identity())
  #expect(copy?.identity.mailbox == "Deleted Messages")
  #expect(await runner.requests.count == 1)
}

@Test(arguments: [
  ("imap.gmail.com", "Junk", true), ("IMAP.GoogleMail.com.", "Spam", true),
  ("imap.gmail.com", "[Gmail]/Spam", false), ("imap.googlemail.com", "[Google Mail]/Spam", false),
  ("imap.notgmail.com", "Junk", false), ("", "Junk", false)
])
func `warns when a Gmail account's Junk mailbox is a label instead of Gmail's Spam`(
  server: String,
  junk: String,
  bypassesSpam: Bool
) async throws {
  let runner = StubAppleEvents([
    .destinationNames: [
      .list([.list([.string("INBOX")]), .list([.string(junk)]), .string(server)])
    ]
  ])
  let destinations = try await AppleMailAdapter(runner: runner).destinations(accountID: "account-A")
  #expect(destinations.isUnambiguous)
  #expect(destinations.junkBypassesGmailSpam == bypassesSpam)
}

@Test
@MainActor
func `decodes Apple Event booleans and integers too large for AppleScript integers`() throws {
  for (source, expected) in [
    ("return true", ScriptValue.boolean(true)),
    ("return false", .boolean(false)),
    ("return {true, false}", .list([.boolean(true), .boolean(false)])),
    ("return {536870911, 3000000000}", .list([.integer(536_870_911), .integer(3_000_000_000)])),
    ("return 1.5", .string(""))
  ] {
    let script = try #require(NSAppleScript(source: source))
    #expect(ScriptValue.decode(unsafe script.executeAndReturnError(nil)) == expected)
  }
  var size = Int64(5_000_000_000)
  let wide = try #require(
    unsafe NSAppleEventDescriptor(descriptorType: typeSInt64, bytes: &size, length: 8)
  )
  #expect(ScriptValue.decode(wide) == .integer(5_000_000_000))
}

@Test
func `persists Inbox sweep progress and wraps after the last page`() async throws {
  let store = try testStore()
  try await MailHealthRepository.update(store, accountID: "account", name: "Test") {
    $0.complete(count: 20, total: 21)
  }
  let restarted = try Store(url: store.url)
  #expect(try await MailHealthRepository.load(restarted)["account"]?.nextOffset == 20)
  try await MailHealthRepository.update(store, accountID: "other", name: "Other") {
    $0.failure = "unavailable"
  }
  try await MailHealthRepository.update(store, accountID: "account", name: "Test") {
    $0.complete(count: 1, total: 21)
  }
  let health = try await MailHealthRepository.load(store)
  #expect(health["account"]?.nextOffset == 0)
  #expect(health["account"]?.lastCompletedSweep != nil)
  #expect(health["other"]?.failure == "unavailable")
}

@Test
func `persists the unreadable count with sweep progress`() async throws {
  let store = try testStore()
  try await MailHealthRepository.update(store, accountID: "account", name: "Test") {
    $0.complete(count: 2, total: 3, unavailable: 1)
  }
  let resumed = try await MailHealthRepository.load(try Store(url: store.url))["account"]
  #expect(resumed?.nextOffset == 2)
  #expect(resumed?.unavailableCount == 1)
}

@Test
func `reports the completed sweep's unreadable count until the next sweep completes`() {
  var health = MailScanHealth(accountName: "Test")
  health.complete(count: 2, total: 3, unavailable: 1)
  health.complete(count: 1, total: 3)
  #expect(health.nextOffset == 0)
  #expect(health.unavailableCount == 1)
  health.complete(count: 0, total: 0)
  #expect(health.unavailableCount == 0)
}

/// Creating the training folders against scripted folder lists and Inbox and Junk names.
///
/// Mail lists an account's nested mailboxes by their own names alone, so the listings hold leaves.
private enum TrainingFolderCreation {
  static let leaves = ["Train as Spam", "Train as Phishing"]
  static let names = ScriptValue.list([
    .list([.string("INBOX")]), .list([.string("Junk")]), .string("imap.example.org")
  ])

  static func row(_ path: [String], account: String = "account-A") -> ScriptValue {
    .list([.string(account), .list(path.map(ScriptValue.string))])
  }
  static func listing(created: Bool) -> ScriptValue {
    let created = created ? leaves.map { [$0] } : []
    return .list(
      (([["INBOX"], ["Junk"]] + created).map { row($0) })
        + [row(["Train as Spam"], account: "account-B")]
    )
  }
  static func conflicts(_ names: [String] = []) -> ScriptValue {
    .list(names.map(ScriptValue.string))
  }
  static func adapter(_ runner: StubAppleEvents) -> AppleMailAdapter {
    AppleMailAdapter(runner: runner, folderListRetryDelay: .zero)
  }
  static func create(_ adapter: AppleMailAdapter, _ leaves: [String] = leaves) async throws
    -> [MailFolder]
  {
    try await adapter.createFolders(accountID: "account-A", parent: "SpamWise", leaves: leaves)
  }
}

@Test
func `creates training folders inside the named account on the interactive lane`() async throws {
  let runner = StubAppleEvents([
    .destinationNames: [TrainingFolderCreation.names],
    .folderList: [TrainingFolderCreation.listing(created: true)],
    .folderCreate: [TrainingFolderCreation.conflicts()]
  ])
  let folders = try await TrainingFolderCreation.create(TrainingFolderCreation.adapter(runner))
  #expect(folders.map(\.path) == TrainingFolderCreation.leaves.map { [$0] })
  #expect(folders.allSatisfy { $0.accountID == "account-A" })
  #expect(
    await runner.requests.contains(
      .createFolders(
        accountID: "account-A",
        parent: "SpamWise",
        leaves: TrainingFolderCreation.leaves
      )
    )
  )
  #expect(await runner.lanes.allSatisfy { $0 == .interactive })
  #expect(MailScripts.library.contains("tell targetAccount"))
}

@Test
func `resolves training folders that Mail lists only after a re-read`() async throws {
  let runner = StubAppleEvents([
    .destinationNames: [TrainingFolderCreation.names],
    .folderList: [
      TrainingFolderCreation.listing(created: false),
      TrainingFolderCreation.listing(created: false),
      TrainingFolderCreation.listing(created: true)
    ],
    .folderCreate: [TrainingFolderCreation.conflicts()]
  ])
  _ = try await TrainingFolderCreation.create(TrainingFolderCreation.adapter(runner))
  #expect(await runner.requests.count { $0.handler == .folderList } == 3)
}

@Test
func `fails when training folders never appear in Mail's folder list`() async throws {
  let runner = StubAppleEvents([
    .destinationNames: [TrainingFolderCreation.names],
    .folderList: [TrainingFolderCreation.listing(created: false)],
    .folderCreate: [TrainingFolderCreation.conflicts()]
  ])
  await #expect(throws: IntegrationError.folderUnresolved) {
    try await TrainingFolderCreation.create(TrainingFolderCreation.adapter(runner))
  }
}

@Test(arguments: [["Train as Spam", "Junk"], ["INBOX"], ["inbox"]])
func `refuses a training folder named like the Inbox or Junk without asking Mail to create it`(
  leaves: [String]
) async throws {
  let runner = StubAppleEvents([.destinationNames: [TrainingFolderCreation.names]])
  await #expect(throws: IntegrationError.self) {
    try await TrainingFolderCreation.create(TrainingFolderCreation.adapter(runner), leaves)
  }
  #expect(await runner.requests.allSatisfy { $0.handler != .folderCreate })
}

@Test
func `refuses a training folder name that a mailbox outside the parent already has`() async throws {
  let runner = StubAppleEvents([
    .destinationNames: [TrainingFolderCreation.names],
    .folderCreate: [TrainingFolderCreation.conflicts(["Train as Phishing"])]
  ])
  await #expect(throws: IntegrationError.folderNameInUse("Train as Phishing")) {
    try await TrainingFolderCreation.create(TrainingFolderCreation.adapter(runner))
  }
  #expect(await runner.requests.allSatisfy { $0.handler != .folderList })
}

@Test
func `reads the read status and flag of Inbox messages in one handler call`() async throws {
  let runner = StubAppleEvents([
    .inboxStates: [
      .list([
        .list([.string("<Kept@example.org>"), .boolean(true), .integer(-1)]),
        .list([.string("flagged@example.org"), .boolean(false), .integer(1)])
      ])
    ]
  ])
  let states = try await AppleMailAdapter(runner: runner).inboxStates(
    accountID: "account-A",
    receivedSince: Date(timeIntervalSince1970: 0),
    receivedBefore: Date(timeIntervalSince1970: 100)
  )
  #expect(
    states == [
      InboxMessageState(messageID: "Kept@example.org", isRead: true, flagIndex: -1),
      InboxMessageState(messageID: "flagged@example.org", isRead: false, flagIndex: 1)
    ]
  )
  #expect(await runner.requests.count == 1)
}

@Test
func `rejects an Inbox state row that isn't a message ID, read status and flag`() async throws {
  let runner = StubAppleEvents([.inboxStates: [.list([.list([.string("id"), .integer(1)])])]])
  await #expect(throws: IntegrationError.scriptFailed) {
    try await AppleMailAdapter(runner: runner).inboxStates(
      accountID: "account-A",
      receivedSince: .now,
      receivedBefore: nil
    )
  }
}
