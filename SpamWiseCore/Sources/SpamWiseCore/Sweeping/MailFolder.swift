public import Foundation

/// An exact account-scoped mailbox path resolved through Mail.app.
public struct MailFolder: Codable, Sendable, Hashable, Identifiable {
  /// Stable Mail account identifier.
  public var accountID: String
  /// Hierarchical mailbox names; names are never interpreted as script syntax.
  public var path: [String]
  /// Stable identity for this configured account and path.
  public var id: String { stableHash(Data(([accountID] + path).joined(separator: "\u{0}").utf8)) }
  /// Human-readable hierarchy for configuration and diagnostics.
  public var displayName: String { path.joined(separator: " / ") }
  /// Creates an explicit mailbox reference without assuming it exists.
  public init(accountID: String, path: [String]) { self.accountID = accountID; self.path = path }
}

/// Opt-in filtering of a folder other than Inbox; removing or renaming the mailbox fails closed.
public struct MailFolderPlan: Codable, Sendable, Identifiable, Equatable {
  /// Exact configured mailbox path.
  public var folder: MailFolder
  /// Automatic processing remains off until explicitly enabled.
  public var enabled = false
  /// Earliest received date for filtering.
  public var startDate = Date()
  /// Stable plan identity shared with its scope.
  public var id: String { folder.id }
  /// Creates a disabled plan for staged configuration.
  public init(folder: MailFolder) { self.folder = folder }
  /**
   Decodes a plan, refusing one saved for another purpose.

   Earlier versions also saved dedicated training folders as plans, which training folders
   replace; decoding such a plan fails rather than filtering its folder.
   */
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    guard
      (try values.decodeIfPresent(String.self, forKey: .purpose)).map({ $0 == "filter" }) ?? true
    else {
      throw DecodingError.dataCorruptedError(
        forKey: .purpose,
        in: values,
        debugDescription: "Unsupported folder purpose"
      )
    }
    self.init(folder: try values.decode(MailFolder.self, forKey: .folder))
    enabled = values.lenient(.enabled, default: false)
    startDate = values.lenient(.startDate, default: startDate)
  }
  /// Encodes the plan without a purpose.
  public func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(folder, forKey: .folder)
    try values.encode(enabled, forKey: .enabled)
    try values.encode(startDate, forKey: .startDate)
  }
  private enum CodingKeys: String, CodingKey { case folder, enabled, startDate, purpose }
}

/// A decoded element, or nil when it could not be decoded.
struct LenientElement<Value: Decodable>: Decodable {
  let value: Value?

  init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

/// The four dedicated folders, in one account's `SpamWise` folder, whose placements teach SpamWise.
public struct TrainingFolderSet: Codable, Sendable, Equatable {
  /// The intents that have a folder; Good has none, because dragging mail to Inbox means Good.
  public static let intents: [CorrectionIntent] = [
    .unwantedSender, .unwantedMarketing, .spam, .phishing
  ]
  /// The folder that holds the other training folders.
  public static let parentName = "SpamWise"
  /// Automatic processing of every folder in the set remains off until explicitly enabled.
  public var enabled = false
  /// The set's folders, one per intent at most.
  public var entries: [Entry]

  /// Creates a disabled set.
  public init(entries: [Entry] = []) { self.entries = entries }

  /// Decodes each field independently, dropping entries that cannot be read.
  public init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    enabled = values.lenient(.enabled, default: false)
    entries = values.lenient(.entries, default: [LenientElement<Entry>]()).compactMap(\.value)
      .filter { Self.intents.contains($0.intent) }
  }
  /// The entry whose folder has `folderID`.
  public func entry(forFolderID folderID: String) -> Entry? {
    entries.first { $0.folder.id == folderID }
  }
  /// The entry for `intent`.
  public func entry(for intent: CorrectionIntent) -> Entry? {
    entries.first { $0.intent == intent }
  }

  private enum CodingKeys: String, CodingKey { case enabled, entries }

  /// One training folder, resolved to its exact mailbox.
  public struct Entry: Codable, Sendable, Equatable, Identifiable {
    /// What placing a message in the folder means.
    public var intent: CorrectionIntent
    /// The folder's exact mailbox path.
    public var folder: MailFolder
    /// Whether the folder was observed empty, so earlier placements cannot be mistaken for new ones.
    public var baselineValidated = false
    /// Stable identity of the folder.
    public var id: String { folder.id }
    /// Creates an entry whose baseline is not yet validated.
    public init(intent: CorrectionIntent, folder: MailFolder) {
      self.intent = intent; self.folder = folder
    }
    /// Decodes an entry, requiring its intent and folder.
    public init(from decoder: any Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      self.init(
        intent: try values.decode(CorrectionIntent.self, forKey: .intent),
        folder: try values.decode(MailFolder.self, forKey: .folder)
      )
      baselineValidated = values.lenient(.baselineValidated, default: false)
    }
    private enum CodingKeys: String, CodingKey { case intent, folder, baselineValidated }
  }
}
