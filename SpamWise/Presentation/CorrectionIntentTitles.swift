import SwiftUI
import SpamWiseCore

extension CorrectionIntent {
  /// The noun the app uses for this intent: Good, Unwanted Sender, Unwanted Marketing, Spam or Phishing.
  var localizedTitle: String {
    switch self {
      case .good: String(localized: "Good")
      case .unwantedSender: String(localized: "Unwanted Sender")
      case .unwantedMarketing: String(localized: "Unwanted Marketing")
      case .spam: String(localized: "Spam")
      case .phishing: String(localized: "Phishing")
    }
  }

  /// The command that corrects a decision to this intent.
  var correctionTitle: String {
    switch self {
      case .good: String(localized: "Mark as Good")
      case .unwantedSender: String(localized: "Mark as Unwanted Sender")
      case .unwantedMarketing: String(localized: "Mark as Unwanted Marketing")
      case .spam: String(localized: "Mark as Spam")
      case .phishing: String(localized: "Mark as Phishing")
    }
  }

  /// What the correction does, in the user's words, for help text.
  var localizedMeaning: String {
    switch self {
      case .good: String(localized: "You want this mail.")
      case .unwantedSender:
        String(
          localized: "Nothing from this sender, ever. It isn’t spam, and teaches nothing else."
        )
      case .unwantedMarketing:
        String(localized: "Keep this sender, but junk this kind of mail from them.")
      case .spam: String(localized: "Bulk junk from nobody you know.")
      case .phishing: String(localized: "This message is trying to trick you.")
    }
  }

  /// The accessibility identifier of this intent's button.
  var accessibilityIdentifier: String { "correction." + rawValue }

  /// The key that, with ⌥⌘, chooses this correction in Activity; nil when it has no shortcut.
  var shortcutKey: KeyEquivalent? {
    switch self {
      case .good: "g"
      case .spam: "j"
      case .unwantedSender: "b"
      case .unwantedMarketing, .phishing: nil
    }
  }

  /// The keyboard shortcut that corrects a decision to this intent, if it has one.
  var shortcut: KeyboardShortcut? {
    shortcutKey.map { KeyboardShortcut($0, modifiers: [.command, .option]) }
  }

  /// Whether the correction asks before it acts on a sender SpamWise couldn’t verify.
  var asksAboutUnverifiedSender: Bool { isSenderPreference }
}
