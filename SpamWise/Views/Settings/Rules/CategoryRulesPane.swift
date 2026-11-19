import SwiftUI
import SpamWiseCore

/// Category rules: the kinds of mail SpamWise junks from one sender or domain, with Remove.
struct CategoryRulesPane: View {
  let rules: RulesModel

  var body: some View {
    VStack(alignment: .leading) {
      Text(
        "A category rule junks only the kinds of mail it names from a sender. Everything else from that sender is decided as usual."
      )
      .foregroundStyle(.secondary).accessibilityIdentifier("settings.categoryRules.content")
      List(rules.categoryRuleList) { rule in
        LabeledContent {
          Button("Remove") { rules.removeCategoryRule(rule.id) }
            .accessibilityIdentifier("rules.category.remove")
        } label: {
          Text(rule.localizedDescription)
            .accessibilityIdentifier("settings.categoryRule.\(rule.scope.rawValue).\(rule.value)")
        }
      }
      .overlay {
        if rules.categoryRuleList.isEmpty {
          ContentUnavailableView(
            "No Category Rules",
            systemImage: "line.3.horizontal.decrease",
            description: Text(
              "Mark a message as Unwanted Marketing to junk that kind of mail from its sender."
            )
          )
        }
      }
      if rules.categoryRules.isBusy {
        ProgressView { Text("Updating category rules…") }.labelsHidden().controlSize(.small)
      }
      OperationStatusView(operation: rules.categoryRules)
    }
  }
}

extension SenderCategoryRule {
  /// What the rule does, such as “Junk promotions and surveys from retailer.com”.
  var localizedDescription: String {
    let kinds = categories.map(\.localizedName).sorted().formatted(.list(type: .and))
    return String(localized: "Junk \(kinds) from \(value)")
  }
}

#Preview("Category rules") {
  let model = PreviewHelper.model()
  CategoryRulesPane(rules: model.rules).padding()
}
