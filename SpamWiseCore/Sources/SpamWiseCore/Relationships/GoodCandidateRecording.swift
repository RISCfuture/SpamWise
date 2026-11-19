import Foundation

extension AppState {
  /// Remembers kept mail as a candidate for a weak Good sample; `learning` and ``goodCandidates`` must be loaded.
  mutating func rememberGoodCandidate(
    message: ParsedMessage,
    evidence: EvidenceBundle,
    identity: MessageIdentity
  ) {
    goodCandidates.add(
      message: message,
      evidence: evidence,
      identity: identity,
      learning: learning
    )
  }

  /// Promotes the matching candidates to weak Good samples; `learning` and ``goodCandidates`` must be loaded.
  @discardableResult
  mutating func promoteGoodCandidates(where matches: (GoodCandidate) -> Bool) -> Int {
    goodCandidates.promote(into: &learning, where: matches)
  }
}
