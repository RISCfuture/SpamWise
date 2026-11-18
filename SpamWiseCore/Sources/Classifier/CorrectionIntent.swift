/// What a user wants to happen to a message and its sender, in the user's own words.
public enum CorrectionIntent: String, Codable, Sendable, CaseIterable {
  /// The user wants this mail.
  case good
  /// The user wants nothing from this sender, though the mail is not spam.
  case unwantedSender = "unwantedSender"
  /// The user wants to keep the sender but junk this kind of mail from it.
  case unwantedMarketing = "unwantedMarketing"
  /// Bulk junk from nobody the user knows.
  case spam
  /// Mail that is trying to trick the user.
  case phishing

  /// The label the corrected message takes.
  public var label: MailLabel {
    switch self {
      case .good: .inbox
      case .unwantedSender, .unwantedMarketing, .spam, .phishing: .junk
    }
  }
  /// Whether the intent states a preference about the sender, acting only through deterministic rules.
  public var isSenderPreference: Bool {
    switch self {
      case .unwantedSender, .unwantedMarketing: true
      case .good, .spam, .phishing: false
    }
  }
  /// The threat the user reports, for intents that judge the message's content as a threat.
  public var threat: ThreatKind? {
    switch self {
      case .spam: .spam
      case .phishing: .phishing
      case .good, .unwantedSender, .unwantedMarketing: nil
    }
  }
  /// The category the intent gives the corrected message, replacing the model's.
  public var exampleCategory: MailCategory? {
    switch self {
      case .spam: .spam
      case .phishing: .scam
      case .good, .unwantedSender, .unwantedMarketing: nil
    }
  }
  /// Whether the corrected message may be quoted as an example in classification prompts.
  public var quotesExample: Bool { !isSenderPreference }
  /// Whether the corrected message trains learned statistics, fingerprints and campaign signatures.
  public var trainsStatistics: Bool { !isSenderPreference }
  /// Whether a rule for the sender's whole domain may stand in for one for its address.
  public var allowsDomainScope: Bool {
    switch self {
      case .good, .unwantedSender: true
      case .unwantedMarketing, .spam, .phishing: false
    }
  }
}
