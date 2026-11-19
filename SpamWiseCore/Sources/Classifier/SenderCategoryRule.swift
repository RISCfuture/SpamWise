public import Foundation
import MessageModel
public import Signals

/**
 A user's instruction to junk certain kinds of mail from one sender, without deciding the sender's other mail.

 Unlike a ``SenderRule``, it never allows or blocks the sender as a whole; it only moves the
 listed categories to Junk, so the sender's receipts and other mail are left to classification.
 */
public struct SenderCategoryRule: Codable, Sendable, Equatable, Identifiable {
  /// Whether the rule covers one address or a registrable domain.
  public var scope: RuleScope
  /// Normalized address or registrable domain matched by this rule.
  public var value: String
  /// The kinds of mail the rule junks.
  public var categories: Set<MailCategory>
  /// Timestamp of the latest stored update.
  public var updatedAt: Date
  /// Stable identity used for persistence and presentation.
  public var id: String { scope.rawValue + ":" + value }

  /// Creates a rule, normalizing `value` to lowercase.
  public init(
    scope: RuleScope,
    value: String,
    categories: Set<MailCategory>,
    updatedAt: Date = .now
  ) {
    self.scope = scope; self.value = value.lowercased(); self.categories = categories
    self.updatedAt = updatedAt
  }

  /// The categories that the rules matching `address` junk, combined.
  public static func categories(for address: String, in rules: [Self]) -> Set<MailCategory> {
    rules.filter { $0.matches(address: address) }.reduce(into: []) { $0.formUnion($1.categories) }
  }

  /// The rules that cover mail from `address`.
  public static func matching(address: String, in rules: [Self]) -> [Self] {
    rules.filter { $0.matches(address: address) }
  }

  /// Whether the rule covers mail from `address`, by the address itself or its registrable domain.
  public func matches(address: String) -> Bool {
    let address = address.lowercased()
    switch scope {
      case .address: return address == value
      case .domain: return DomainResolver().domain(ofAddress: address) == value
    }
  }
}
