import SwiftUI
import SpamWiseCore

/// The questions a decision correction raises: an unverified sender, or a rule that overrides it.
struct CorrectionPrompts: View {
  let corrections: CorrectionsModel
  let row: DecisionRecord

  var body: some View {
    if let pending = corrections.pendingDecision, pending.record.id == row.id {
      UnverifiedSenderPrompt(
        message: UnverifiedSenderPrompt.message(sender: row.displaySender, intent: pending.intent),
        confirmTitle: Self.confirmTitle(for: pending),
        skipTitle: pending.intent == .unwantedSender ? "Report as Phishing" : nil,
        cancel: corrections.cancelPendingDecision,
        skip: corrections.confirmPendingDecisionAsPhishing,
        confirm: corrections.confirmPendingDecision
      )
    }
    if let followUp = corrections.categoryFollowUp, followUp.recordID == row.id {
      CategoryFollowUpPrompt(
        followUp: followUp,
        apply: corrections.applyCategoryFollowUp,
        dismiss: corrections.dismissCategoryFollowUp
      )
    }
    if let conflict = corrections.conflict, conflict.recordID == row.id {
      RuleConflictPrompt(
        rule: conflict.rule,
        keep: corrections.keepConflictingRule,
        remove: corrections.removeConflictingRule
      )
    }
    OperationStatusView(operation: corrections.ruleRemoval)
  }
}

extension CorrectionPrompts {
  /// The button that goes ahead despite an unverified sender: Block Anyway, or Continue.
  fileprivate static func confirmTitle(for pending: PendingCorrection) -> LocalizedStringKey {
    switch (pending.intent, pending.scope) {
      case (.unwantedSender, .domain): "Block Domain Anyway"
      case (.unwantedSender, .address): "Block Sender Anyway"
      default: "Continue"
    }
  }
}

/// A warning that acting on an unverified sender may also affect the real sender, with a choice.
struct UnverifiedSenderPrompt: View {
  let message: String
  let confirmTitle: LocalizedStringKey
  var skipTitle: LocalizedStringKey?
  /// Whether Return chooses the skip, the choice that acts on no unverified sender.
  var skipIsDefault = false
  let cancel: () -> Void
  var skip: () -> Void = {}
  let confirm: () -> Void

  var body: some View {
    InlineWarning(text: message, identifier: "correction.warning") {
      Button("Cancel", action: cancel)
      if let skipTitle {
        Button(skipTitle, action: skip).keyboardShortcut(skipIsDefault ? .defaultAction : nil)
      }
      Button(confirmTitle, action: confirm).accessibilityIdentifier("correction.warning.confirm")
    }
  }

  static func message(sender: String, intent: CorrectionIntent) -> String {
    switch intent {
      case .unwantedMarketing:
        String(
          localized:
            "SpamWise couldn’t verify that this message came from \(sender). If the address is forged, junking this kind of mail from it may also send the real sender’s mail to Junk."
        )
      default:
        String(
          localized:
            "SpamWise couldn’t verify that this message came from \(sender). If the address is forged, blocking it also sends the real sender’s mail to Junk."
        )
    }
  }
}

/// An offer to apply a correction's preference to every message of its kind.
struct CategoryFollowUpPrompt: View {
  let followUp: CategoryFollowUp
  let apply: () -> Void
  let dismiss: () -> Void

  var body: some View {
    VStack(alignment: .leading) {
      Text(Self.question(followUp)).accessibilityIdentifier("correction.followUp")
      HStack {
        Button("Just This Sender", action: dismiss)
        Button(Self.applyTitle(followUp.preference), action: apply)
          .accessibilityIdentifier("correction.followUp.apply")
      }
    }
  }

  static func question(_ followUp: CategoryFollowUp) -> String {
    String(
      localized:
        "SpamWise saw this as \(followUp.category.localizedName). Do the same for all of them?"
    )
  }

  private static func applyTitle(_ preference: GraymailPreference) -> LocalizedStringKey {
    switch preference {
      case .keep: "Keep All in Inbox"
      case .review: "Flag All for Review"
      case .junk: "Move All to Junk"
    }
  }
}

/// A warning that a sender rule still overrides a correction, with the choice to remove it.
struct RuleConflictPrompt: View {
  let rule: SenderRule
  let keep: (() -> Void)?
  let remove: () -> Void

  var body: some View {
    InlineWarning(text: rule.overridingDescription, identifier: "correction.conflict") {
      if let keep { Button("Keep Rule", action: keep) }
      Button("Remove Rule", action: remove).accessibilityIdentifier("correction.conflict.remove")
    }
  }
}

/// A tinted warning followed by the buttons that resolve it.
struct InlineWarning<Actions: View>: View {
  let text: String
  let identifier: String
  @ViewBuilder let actions: Actions

  var body: some View {
    VStack(alignment: .leading) {
      Label {
        Text(text).accessibilityIdentifier(identifier)
      } icon: {
        Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
          .accessibilityLabel("Warning")
      }
      HStack { actions }
    }
  }
}

extension SenderRule {
  /// How this rule still decides a sender’s mail after a correction it overrides.
  var overridingDescription: String {
    switch disposition {
      case .block:
        String(localized: "Your Block rule for \(value) still sends this sender’s mail to Junk.")
      case .allow:
        String(
          localized: "Your Allow rule for \(value) still sends this sender’s mail to the Inbox."
        )
    }
  }
}

#Preview("Unverified sender") {
  Form {
    UnverifiedSenderPrompt(
      message: UnverifiedSenderPrompt.message(
        sender: "alice@friend.example",
        intent: .unwantedSender
      ),
      confirmTitle: "Block Sender Anyway",
      cancel: {},
      confirm: {}
    )
  }.formStyle(.grouped)
}
#Preview("Category follow-up") {
  if let followUp = PreviewHelper.categoryFollowUp {
    Form { CategoryFollowUpPrompt(followUp: followUp, apply: {}, dismiss: {}) }
      .formStyle(.grouped)
  }
}
#Preview("Overriding rule") {
  Form {
    RuleConflictPrompt(
      rule: SenderRule(scope: .domain, value: "shop.example", disposition: .block),
      keep: {},
      remove: {}
    )
  }.formStyle(.grouped)
}
