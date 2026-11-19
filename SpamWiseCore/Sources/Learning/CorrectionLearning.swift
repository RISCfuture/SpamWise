public import Classifier
public import Foundation
public import MessageModel
public import Signals

/// Retrieves bounded explicit examples using deterministic lexical similarity.
public enum CorrectionRetrieval {
  private static let maximumExamples = 100
  private static let senderMatchBonus = 1.0
  private static let domainMatchBonus = 0.25
  private static let otherLabelScoreFloor = 0.1
  private static let minimumLimitForOtherLabel = 2
  /**
   Selects relevant corrections; sender and content matches outrank recency.

   - Parameters:
     - message: The message the examples are for.
     - corrections: The saved corrections to choose from.
     - limit: The most examples to return; never more than 100. From a limit of two, the last
       slot goes to the best-matching example of the other label when every example selected
       shares one label and such an example clears a similarity floor, so a run of one kind
       of correction doesn't crowd out the other.
     - senderAuthenticated: Whether trusted authentication confirmed the From domain.
       Only then do examples from the same sender or domain rank higher, because a forged From
       address must not pull in the examples of the sender it imitates.
   */
  public static func examples(
    for message: ParsedMessage,
    from corrections: [CorrectionExample],
    limit: Int = 40,
    senderAuthenticated: Bool = false
  ) -> [CorrectionExample] {
    let candidates = LearningText.uniqueCorrections(corrections)
    let query = Set(LearningText.tokens(message.subject + " " + message.text))
    let documents = candidates.map { Set(LearningText.tokens($0.subject + " " + $0.excerpt)) }
    var frequencies: [String: Int] = [:]
    for document in documents {
      for token in document { frequencies[token, default: 0] += 1 }
    }
    let domain =
      senderAuthenticated ? DomainResolver().domain(ofAddress: message.fromAddress) : nil
    let sender = senderAuthenticated ? message.fromAddress.lowercased() : nil
    let scored = zip(candidates, documents).map { example, tokens in
      let overlap = query.intersection(tokens).sorted().reduce(0.0) {
        $0 + log(1 + Double(candidates.count) / Double(frequencies[$1, default: 1]))
      }
      let similarity = overlap / sqrt(Double(max(1, query.count * tokens.count)))
      let senderBonus = example.sender.lowercased() == sender ? senderMatchBonus : 0
      let domainBonus = domain != nil && example.domain == domain ? domainMatchBonus : 0
      return ScoredCorrection(example: example, score: similarity + senderBonus + domainBonus)
    }
    let ranked = scored.sorted {
      $0.score == $1.score ? LearningText.newer($0.example, $1.example) : $0.score > $1.score
    }
    return balanced(ranked, limit: min(maximumExamples, max(0, limit)))
  }
  /// The first `limit` of `ranked`, with the best example of the other label in the last slot when all of them share a label.
  private static func balanced(_ ranked: [ScoredCorrection], limit: Int) -> [CorrectionExample] {
    var selected = Array(ranked.prefix(limit))
    if limit >= minimumLimitForOtherLabel, let label = selected.first?.example.label,
      selected.allSatisfy({ $0.example.label == label }),
      let other = ranked.dropFirst(limit).first(where: {
        $0.example.label != label && $0.score >= otherLabelScoreFloor
      })
    {
      selected[selected.count - 1] = other
    }
    return selected.map(\.example)
  }
  private struct ScoredCorrection {
    let example: CorrectionExample
    let score: Double
  }
}

/// A proposed domain preference that requires explicit user application.
public struct PolicySuggestion: Codable, Sendable, Equatable, Identifiable {
  /// Stable identity of the proposed domain and disposition.
  public var id: String { domain + ":" + label.rawValue }
  /// Domain shared by the supporting corrections.
  public let domain: String
  /// Suggested binary label; Review never proposes a blocking rule.
  public let label: MailLabel
  /// Explicit corrections supporting this suggestion.
  public let correctionIDs: [UUID]
}

/// Finds repeated preferences without modifying policy or sender rules.
public enum PolicyDistiller {
  private static let minimumCorrections = 3
  private static let minimumAddresses = 2
  private static let maximumSuggestions = 10
  /**
   Requires at least three distinct corrections from at least two addresses and no contrary label.

   Shared mailbox providers and domains that already have a domain rule or a category rule are
   never suggested.
   */
  public static func suggestions(
    from corrections: [CorrectionExample],
    rules: [SenderRule],
    categoryRules: [SenderCategoryRule] = [],
    limit: Int = 10
  ) -> [PolicySuggestion] {
    let resolver = DomainResolver()
    let decided = Set(
      rules.filter { $0.scope == .domain }.map(\.value)
        + categoryRules.compactMap {
          $0.scope == .domain ? $0.value : resolver.domain(ofAddress: $0.value)
        }
    )
    let groups = Dictionary(
      grouping: LearningText.uniqueCorrections(corrections).filter(\.supportsSenderSuggestion)
    ) { $0.domain }
    return groups.compactMap { domain, examples -> PolicySuggestion? in
      guard let domain, !domain.isEmpty, !decided.contains(domain.lowercased()),
        !SharedMailboxDomains.contains(domain), examples.count >= minimumCorrections,
        Set(examples.map { $0.sender.lowercased() }).count >= minimumAddresses,
        let label = examples.first?.label, label != .review,
        examples.allSatisfy({ $0.label == label })
      else { return nil }
      return PolicySuggestion(
        domain: domain,
        label: label,
        correctionIDs: examples.map(\.id).sorted { $0.uuidString < $1.uuidString }
      )
    }.sorted {
      $0.correctionIDs.count == $1.correctionIDs.count
        ? $0.id < $1.id : $0.correctionIDs.count > $1.correctionIDs.count
    }.prefix(min(maximumSuggestions, max(0, limit))).map(\.self)
  }
}

extension CorrectionExample {
  /// Whether the example speaks to how the user feels about the whole sender; examples without an intent are treated as such.
  fileprivate var supportsSenderSuggestion: Bool {
    intent.map { [.good, .unwantedSender].contains($0) } ?? true
  }
  /// Whether the example speaks to how the user feels about a kind of mail; examples without an intent are treated as such.
  fileprivate var supportsCategorySuggestion: Bool {
    intent.map { [.good, .unwantedMarketing].contains($0) } ?? true
  }
}

/// A change to one graymail category's preference that the user's corrections consistently ask for.
public struct CategorySuggestion: Sendable, Equatable, Identifiable {
  /// Stable identity of the category and preference.
  public var id: String { category.rawValue + ":" + preference.rawValue }
  /// The graymail category the corrections share.
  public let category: MailCategory
  /// The preference the corrections imply.
  public let preference: GraymailPreference
  /// How many distinct sender domains the supporting corrections came from.
  public let domainCount: Int
}

extension PolicyDistiller {
  /**
   Suggests a category preference when at least three corrections of that category, from at
   least two domains, all imply the same preference and it differs from the current one.

   Examples without a category, such as imported ones, never support a suggestion.
   */
  public static func categorySuggestions(
    from corrections: [CorrectionExample],
    preferences: CategoryPreferences
  ) -> [CategorySuggestion] {
    let groups = Dictionary(
      grouping: LearningText.uniqueCorrections(corrections).filter {
        $0.category?.isGraymail == true && $0.supportsCategorySuggestion
      }
    ) { $0.category ?? .unknown }
    return groups.compactMap { category, examples -> CategorySuggestion? in
      let implied = Set(examples.map { GraymailPreference(correctedTo: $0.label) })
      let domains = Set(examples.map { ($0.domain ?? $0.sender).lowercased() })
      guard examples.count >= minimumCorrections, domains.count >= minimumAddresses,
        implied.count == 1, let preference = implied.first,
        preference != preferences[category]
      else { return nil }
      return CategorySuggestion(
        category: category,
        preference: preference,
        domainCount: domains.count
      )
    }.sorted { ($0.domainCount, $1.id) > ($1.domainCount, $0.id) }
  }
}

extension GraymailPreference {
  /// The preference a correction to `label` expresses for its message's category.
  public init(correctedTo label: MailLabel) {
    switch label {
      case .inbox: self = .keep
      case .review: self = .review
      case .junk: self = .junk
    }
  }
}

enum LearningText {
  private static let maximumTextCharacters = 8000
  private static let maximumTokenCharacters = 40
  private static let minimumTokenCharacters = 3
  private static let maximumTokens = 512
  private static let maximumCorrections = 1000
  static let stopWords: Set<String> = [
    "the", "and", "for", "you", "your", "this", "that", "with", "from", "are", "was", "will",
    "have",
    "has", "our", "not", "can", "all", "but", "into", "www", "com", "http", "https"
  ]

  static func tokens(_ text: String) -> [String] {
    String(text.prefix(maximumTextCharacters)).lowercased().split { !$0.isLetter && !$0.isNumber }
      .map { String($0.prefix(maximumTokenCharacters)) }
      .filter { $0.count >= minimumTokenCharacters && !stopWords.contains($0) }.prefix(
        maximumTokens
      )
      .map(\.self)
  }

  /// Selects distinct tokens with the smallest stable hashes, independent of spelling and order.
  static func hashSample(_ text: String, limit: Int) -> [String] {
    Set(tokens(text)).map { (stableHash(Data($0.utf8)), $0) }.sorted(by: <).prefix(limit).map(
      \.1
    )
  }

  static func newer(_ lhs: CorrectionExample, _ rhs: CorrectionExample) -> Bool {
    lhs.date == rhs.date ? lhs.id.uuidString < rhs.id.uuidString : lhs.date > rhs.date
  }

  static func uniqueCorrections(_ corrections: [CorrectionExample]) -> [CorrectionExample] {
    var seen: Set<String> = []
    return corrections.sorted(by: newer).prefix(maximumCorrections).filter {
      seen.insert(
        $0.sender.lowercased() + "\n" + $0.subject.lowercased() + "\n" + $0.excerpt.lowercased()
      ).inserted
    }
  }
}
