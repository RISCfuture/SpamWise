import Classifier
public import Foundation
public import MessageModel
public import Signals

/**
 Mail that SpamWise kept in the Inbox and that may become a weak Good sample once the user
 replies to it or reads it and leaves it there.
 */
public struct GoodCandidate: Codable, Sendable, Equatable, Identifiable {
  /// The identity key of the message, which a later correction or placement discards by.
  public let id: String
  /// The account that received the message.
  public let accountID: String?
  /// The normalized RFC Message-ID that a reply's In-Reply-To names.
  public let messageID: String
  /// When the message was first seen.
  public let date: Date
  /// When the message arrived: its Date header, never later than ``date``.
  public let received: Date
  /// The weak Good sample the candidate becomes.
  let sample: LearningSample

  /// The form of a Message-ID that header values and Mail's own listings agree on: without
  /// brackets or surrounding whitespace, and with its case kept, because Message-IDs are case-sensitive.
  public static func normalized(_ messageID: String) -> String {
    messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
  }
}

/// A bounded buffer of ``GoodCandidate``s, kept apart from learning so that remembering kept mail never disturbs a correction's undo.
public struct GoodCandidates: Codable, Sendable, Equatable {
  private static let limit = 1000
  private static let lifetimeSec = 30.0 * 86_400
  private static let dateFormats = ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z"]
  /// Candidates, newest first; at most 1,000, each kept for 30 days.
  public private(set) var entries: [GoodCandidate] = []

  /// Creates an empty buffer.
  public init() {}

  /// Decodes the candidates that this version can read.
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    entries =
      ((try? values.decodeIfPresent([Lenient].self, forKey: .entries)))?
      .compactMap(\.candidate).filter(\.sample.isValid) ?? []
    enforceBounds()
  }

  private static func receivedDate(of message: ParsedMessage) -> Date? {
    guard let header = message.headers["date"]?.first else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    for format in dateFormats {
      formatter.dateFormat = format
      if let date = formatter.date(
        from: header.prefix(while: { $0 != "(" }).trimmingCharacters(in: .whitespaces)
      ) {
        return date
      }
    }
    return nil
  }

  /**
   Remembers kept mail as a candidate, unless `learning` already holds a sample of the same
   content or the message has no Message-ID to match a reply by.

   Candidates older than 30 days are dropped first, and the oldest give way beyond 1,000.
   */
  public mutating func add(
    message: ParsedMessage,
    evidence: EvidenceBundle,
    identity: MessageIdentity,
    learning: LearningState,
    date: Date = .now
  ) {
    expire(now: date)
    let sample = LearningSample.make(
      message: message,
      features: LearningFeatures(evidence),
      label: .inbox,
      provenance: .weakGood,
      date: date
    )
    guard let messageID = identity.messageID.map(GoodCandidate.normalized), !messageID.isEmpty,
      !learning.holdsSample(sample.id)
    else { return }
    entries.removeAll { $0.id == identity.key }
    entries.append(
      GoodCandidate(
        id: identity.key,
        accountID: identity.accountID,
        messageID: messageID,
        date: date,
        received: min(date, Self.receivedDate(of: message) ?? date),
        sample: sample
      )
    )
    enforceBounds()
  }

  /// Drops the candidate of a message that was corrected or placed in a training folder, and any of the same content.
  public mutating func discard(identityKey: String, sampleID: String? = nil) {
    entries.removeAll { $0.id == identityKey || ($0.sample.id == sampleID && sampleID != nil) }
  }

  /// Drops the candidates of `sampleID`'s content.
  public mutating func discard(sampleID: String) {
    entries.removeAll { $0.sample.id == sampleID }
  }

  /// Drops candidates that outlived their 30 days without being promoted.
  public mutating func expire(now: Date = .now) {
    entries.removeAll { now.timeIntervalSince($0.date) > Self.lifetimeSec }
  }

  /**
   Turns the matching candidates into weak Good samples of `learning`, as far as its cap on weak
   samples allows; a candidate that doesn't fit stays until it expires.

   - Parameters:
     - learning: The learning state that receives the weak Good samples.
     - matches: Whether a candidate is the one to promote.
     - date: When the samples are learned.
   - Returns: How many candidates were promoted.
   */
  @discardableResult
  public mutating func promote(
    into learning: inout LearningState,
    where matches: (GoodCandidate) -> Bool,
    date: Date = .now
  ) -> Int {
    var promoted = 0
    for candidate in entries where matches(candidate) {
      guard learning.hasRoomForWeakGood else { break }
      entries.removeAll { $0.id == candidate.id }
      if learning.admitWeakGood(candidate.sample, date: date) { promoted += 1 }
    }
    return promoted
  }

  private mutating func enforceBounds() {
    var seen: Set<String> = []
    entries = entries.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date }
      .filter { seen.insert($0.id).inserted }.prefix(Self.limit).map(\.self)
  }

  private enum CodingKeys: String, CodingKey { case entries }

  private struct Lenient: Decodable {
    let candidate: GoodCandidate?

    init(from decoder: any Decoder) throws { candidate = try? GoodCandidate(from: decoder) }
  }
}
