import Foundation
import Testing
import SpamWiseCore

@Suite
struct `Training folder corrections` {
  private let store: Store
  private let adapter = RecordingAdapter()
  private let pipeline: Pipeline
  /// A message placed in the Train as Unwanted Sender folder.
  private let selected: MailEnvelope
  private let entry: TrainingFolderSet.Entry

  /// Saves an enabled training set whose baselines are validated.
  init() async throws {
    store = try testStore()
    var selected = try envelope()
    let entry = TrainingFolderSet.Entry(
      intent: .unwantedSender,
      folder: .init(
        accountID: "account-A",
        path: [TrainingFolderSet.parentName, TrainingFolders.leafName(for: .unwantedSender)]
      )
    )
    selected.identity.mailbox = entry.folder.path.last
    self.selected = selected
    self.entry = entry
    pipeline = Pipeline(
      store: store,
      classifier: MockClassifier(operation: { _ in
        Issue.record("Deliberate training must not classify first")
        throw ClassificationError.configuration
      })
    )
    try await save(validated: true)
  }

  private func save(validated: Bool, enabled: Bool = true) async throws {
    var entry = entry
    entry.baselineValidated = validated
    var set = TrainingFolderSet(entries: [entry])
    set.enabled = enabled
    let saved = set
    try await StateRepository.editSettings(store) {
      $0.mailOptions.trainingFolders["account-A"] = saved
    }
  }

  @discardableResult
  private func correct(_ intent: CorrectionIntent = .unwantedSender) async throws
    -> DecisionRecord
  {
    try await pipeline.correct(
      envelope: selected,
      intent: intent,
      adapter: adapter,
      trainingPlanID: entry.id
    )
  }

  @discardableResult
  private func observe(
    _ identities: [MessageIdentity] = [],
    sweepComplete: Bool = true,
    canReleaseClaims: Bool = true,
    settling: Set<UUID> = []
  ) async throws -> Bool {
    try await TrainingFolders.observe(
      identities,
      planID: entry.id,
      sweepComplete: sweepComplete,
      canReleaseClaims: canReleaseClaims,
      settling: settling,
      store: store
    )
  }

  private func setOutcome(_ outcome: ActionOutcome, of record: DecisionRecord) async throws {
    try await StateRepository.update(store) { state in
      if let index = state.records.firstIndex(where: { $0.id == record.id }) {
        state.records[index].outcome = outcome
      }
    }
  }

  /// Identities of `count` other messages in the training folder.
  private func otherPlacements(_ count: Int) -> [MessageIdentity] {
    (0..<count).map { index in
      var identity = selected.identity
      identity.messageID = "<other-\(index)@example.org>"
      return identity
    }
  }

  private func state() async throws -> AppState { try await StateRepository.load(store) }

  @Test
  func `refuses corrections from a folder whose baseline is unvalidated`() async throws {
    try await save(validated: false)
    await #expect(throws: TrainingFolderError.planInactive) { try await correct() }
  }

  @Test
  func `refuses corrections from a disabled set`() async throws {
    try await save(validated: true, enabled: false)
    await #expect(throws: TrainingFolderError.planInactive) { try await correct() }
  }

  @Test(arguments: [CorrectionIntent.good, .unwantedMarketing, .spam, .phishing])
  func `refuses a placement whose intent is not the folder's`(_ intent: CorrectionIntent)
    async throws
  {
    await #expect(throws: TrainingFolderError.placementMismatch) { try await correct(intent) }
  }

  @Test
  func `corrects each placement once in dry run without classifying or moving it`()
    async throws
  {
    try await correct()
    await #expect(throws: TrainingFolderError.alreadyClaimed) { try await correct() }
    #expect(try await state().corrections.count == 1)
    #expect(await adapter.actions.isEmpty)
  }

  @Test
  func `keeps claims but not observations a sweep cannot release, and forgets both with the set`()
    async throws
  {
    try await correct()
    try await observe(canReleaseClaims: false)
    let incomplete = try await state()
    #expect(incomplete.trainingClaims.count == 1)
    #expect(incomplete.trainingObservations[entry.id]?.isEmpty == true)
    try await observe([selected.identity], canReleaseClaims: false)
    #expect(try await state().trainingObservations[entry.id]?.isEmpty == true)
    try await TrainingFolders.remove(accountID: "account-A", store: store)
    let removed = try await state()
    #expect(removed.trainingClaims.isEmpty)
    #expect(removed.trainingObservations[entry.id] == nil)
  }

  @Test
  func `releases the claim once a complete sweep no longer finds the message`() async throws {
    let first = try await correct()
    try await observe()
    #expect(try await state().trainingClaims.isEmpty)
    #expect(try await correct().id != first.id)
  }

  @Test(arguments: [ActionOutcome.pending, .requested, .failed])
  func `keeps the claim of a placement awaiting dispatch or whose move is unconfirmed`(
    outcome: ActionOutcome
  ) async throws {
    let record = try await correct()
    try await setOutcome(outcome, of: record)
    try await observe()
    #expect(try await state().trainingClaims.count == 1)
  }

  @Test(arguments: [false, true])
  func `releases a failed live placement's claim only when its move was never sent`(
    neverSent: Bool
  ) async throws {
    let failure = IntegrationError.permissionDenied
    try await enableActions(store)
    await adapter.deny(with: neverSent ? ActionNotAttempted(cause: failure) : failure)
    let failed = try await correct()
    #expect(failed.outcome == .failed)
    try await observe()
    #expect(try await state().trainingClaims.isEmpty == neverSent)
  }

  @Test
  func `releases an applied placement's claim once its move recheck is done`() async throws {
    let record = try await correct()
    try await setOutcome(.applied, of: record)
    try await observe(settling: [record.id])
    #expect(try await state().trainingClaims.count == 1)
    try await observe()
    #expect(try await state().trainingClaims.isEmpty)
  }

  @Test
  func `finishes a traversal larger than it tracks without releasing its claims`() async throws {
    try await correct()
    let others = otherPlacements(RetentionLimits.trainingObservations + 1)
    #expect(try await observe(others, sweepComplete: false))
    let partial = try await state()
    #expect(partial.trainingObservations[entry.id]?.count == RetentionLimits.trainingObservations)
    #expect(try await observe())
    let finished = try await state()
    #expect(finished.trainingClaims.count == 1)
    #expect(finished.trainingObservations[entry.id]?.isEmpty == true)
    #expect(try await !observe())
    #expect(try await state().trainingClaims.isEmpty)
  }
}
