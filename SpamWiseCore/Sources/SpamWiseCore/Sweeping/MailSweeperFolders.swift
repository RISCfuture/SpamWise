import Foundation

extension MailSweeper {
  /**
   The position of the page after `page`, read from `offset`, less the messages its actions moved
   out of the folder; zero completes the traversal.
   */
  private static func folderOffset(after page: MailPage, from offset: Int, departures: Int)
    -> Int
  {
    let end = offset + page.visitedCount
    guard page.visitedCount > 0, end < page.total else { return 0 }
    return max(offset, end - departures)
  }

  /// Sweeps one page of each enabled folder plan in scope; returns the number that failed.
  func sweepFolders(dryRun: Bool, limit: Int, onEvent: @escaping EventHandler) async throws
    -> Int
  {
    let settings = try await currentSettings()
    let selected = settings.mailOptions.accountIDs
    let plans = settings.mailOptions.folderPlans.filter(\.enabled).prefix(FolderPlans.limit)
    var failures = 0
    for plan in plans where selected?.contains(plan.folder.accountID) ?? true {
      try Task.checkCancellation()
      guard try await !currentSettings().paused else { return failures }
      do {
        try await sweepFolder(plan, dryRun: dryRun, limit: limit, onEvent: onEvent)
        await onEvent(.folderSwept(plan))
      } catch {
        try Self.rethrowCancellation(error)
        failures += 1
        let description = describe(error)
        try await MailHealthRepository.update(
          store,
          accountID: Self.healthKey(for: plan),
          name: plan.folder.displayName
        ) { $0.recordFailure(description) }
        await onEvent(.folderFailed(plan, error))
      }
    }
    return failures
  }

  /**
   Handles the plan's next page and advances its cursor past every visited position, less the
   messages the page's actions moved out of the folder.
   */
  private func sweepFolder(
    _ plan: MailFolderPlan,
    dryRun: Bool,
    limit: Int,
    onEvent: @escaping EventHandler
  ) async throws {
    let key = Self.healthKey(for: plan)
    let health = try await MailHealthRepository.load(store, key: key)
    let offset = health?.nextOffset ?? 0
    let page = try await source.folderPage(
      plan.folder,
      offset: offset,
      limit: limit,
      since: plan.startDate
    )
    coverage = SweepCoverage()
    let processed = try await process(
      page,
      accountID: plan.folder.accountID,
      dryRun: dryRun,
      ingestsHistory: false,
      onEvent: onEvent
    )
    guard processed.completed else { return }
    let departures = processed.records.count(where: \.mayHaveLeftMailbox)
    try Task.checkCancellation()
    let coverage = coverage
    let traversalEnds = page.visitedCount == 0 || offset + page.visitedCount >= page.total
    try await MailHealthRepository.update(store, accountID: key, name: plan.folder.displayName) {
      $0.coverage = coverage
      if traversalEnds { $0.note = nil }
      $0.complete(
        through: Self.folderOffset(after: page, from: offset, departures: departures),
        visited: page.visitedCount,
        total: page.total,
        unavailable: page.unavailableCount
      )
    }
  }

  /// Sweeps one page of each training folder of every enabled set in scope; returns the number that failed.
  func sweepTrainingFolders(dryRun: Bool, limit: Int, onEvent: @escaping EventHandler)
    async throws -> Int
  {
    let settings = try await currentSettings()
    let selected = settings.mailOptions.accountIDs
    var failures = 0
    for (accountID, set) in settings.mailOptions.trainingFolders.sorted(by: { $0.key < $1.key })
    where set.enabled && (selected?.contains(accountID) ?? true) {
      for entry in set.entries {
        try Task.checkCancellation()
        guard try await !currentSettings().paused else { return failures }
        do {
          try await sweepTrainingFolder(entry, dryRun: dryRun, limit: limit)
          await onEvent(.trainingFolderSwept(entry))
        } catch {
          try Self.rethrowCancellation(error)
          failures += 1
          let description = describe(error)
          try await MailHealthRepository.update(
            store,
            accountID: Self.healthKey(for: entry.folder),
            name: entry.folder.displayName
          ) { $0.recordFailure(description) }
          await onEvent(.trainingFolderFailed(entry, error))
        }
      }
    }
    return failures
  }

  /**
   Handles the training folder's next page and advances its cursor past every visited position,
   less the messages the page's actions moved out of the folder.

   An empty folder ends its traversal at once, so each sweep costs it a single page read that
   returns no messages.
   */
  private func sweepTrainingFolder(_ entry: TrainingFolderSet.Entry, dryRun: Bool, limit: Int)
    async throws
  {
    let key = Self.healthKey(for: entry.folder)
    let health = try await MailHealthRepository.load(store, key: key)
    let offset = health?.nextOffset ?? 0
    let page = try await source.folderPage(entry.folder, offset: offset, limit: limit, since: nil)
    coverage = SweepCoverage()
    let traversalEnds = page.visitedCount == 0 || offset + page.visitedCount >= page.total
    guard let departures = try await train(page, entry: entry, dryRun: dryRun) else { return }
    let overflowed = try await TrainingFolders.observe(
      page.messages.map(\.identity),
      planID: entry.id,
      sweepComplete: traversalEnds,
      canReleaseClaims: page.unavailableCount == 0 && (health?.unavailableInSweep ?? 0) == 0,
      settling: await pipeline.settlingRecordIDs(),
      store: store
    )
    try Task.checkCancellation()
    let coverage = coverage, note = overflowed ? TrainingFolders.observationLimitNote : nil
    try await MailHealthRepository.update(store, accountID: key, name: entry.folder.displayName) {
      $0.coverage = coverage
      if note != nil || traversalEnds { $0.note = note }
      $0.complete(
        through: Self.folderOffset(after: page, from: offset, departures: departures),
        visited: page.visitedCount,
        total: page.total,
        unavailable: page.unavailableCount
      )
    }
  }

  /**
   Applies each unclaimed placement on a training page as a correction of the folder's intent.

   A placement that cannot be corrected is recorded with a claim, so it is not retried every
   sweep, and the rest of the page continues. Outside dry run, it also moves each placement whose
   correction was saved during dry run.

   - Returns: The number of placements whose correction may have moved them out of the folder,
     or nil when filtering paused or the training folders stopped applying part way through.
   */
  private func train(_ page: MailPage, entry: TrainingFolderSet.Entry, dryRun: Bool) async throws
    -> Int?
  {
    guard entry.baselineValidated else { throw TrainingFolderError.planInactive }
    var departures = 0
    for envelope in page.messages {
      try Task.checkCancellation()
      let key = TrainingFolders.key(planID: entry.id, identity: envelope.identity)
      let claims = try await StateRepository.load(store, StateSlices([.training])).trainingClaims
      if let recordID = claims[key] {
        if !dryRun, try await movesDryRunPlacement(claimedBy: recordID, key: key) {
          departures += 1
        }
        coverage.classified += 1
        continue
      }
      do {
        let correction = try await pipeline.correct(
          envelope: envelope,
          intent: entry.intent,
          adapter: source,
          trainingPlanID: entry.id
        )
        if correction.mayHaveLeftMailbox { departures += 1 }
        coverage.classified += 1
      } catch {
        try Self.rethrowCancellation(error)
        guard try await isActive(entry) else { return nil }
        try await recordTrainingFailure(envelope, folderID: entry.id, error: error)
        coverage.unclassified += 1
      }
    }
    coverage.unclassified += page.unavailableCount
    return departures
  }

  /// Moves a placement corrected during dry run, returning whether the move may have taken it out of the folder.
  private func movesDryRunPlacement(claimedBy recordID: UUID, key: String) async throws -> Bool {
    try await pipeline.dispatchTrainingPlacement(claimedBy: recordID, key: key, adapter: source)?
      .mayHaveLeftMailbox == true
  }

  /// Whether filtering is running and the folder's set is still enabled.
  private func isActive(_ entry: TrainingFolderSet.Entry) async throws -> Bool {
    let settings = try await currentSettings()
    return !settings.paused
      && settings.mailOptions.trainingFolders[entry.folder.accountID].map {
        $0.enabled && $0.entry(forFolderID: entry.id) != nil
      } == true
  }

  private func recordTrainingFailure(
    _ envelope: MailEnvelope,
    folderID: String,
    error: any Error
  ) async throws {
    try await TrainingFolders.recordFailure(
      envelope,
      planID: folderID,
      reason: error is any MessageParsingError ? .messageUnreadable : .processingFailed,
      detail: describe(error),
      store: store
    )
  }
}
