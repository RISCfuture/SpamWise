import Foundation
import Testing
import XCUIAutomation

/// Mail action outcomes, as the correction status identifies them in `correction.status.<outcome>`.
enum MailActionOutcome: String {
  case applied, failed
}

/// The inspector for one recorded decision.
@MainActor
struct DecisionScreen {
  let app: XCUIApplication

  static func waitForLanding(in app: XCUIApplication) throws -> Self {
    try #require(app.buttons["correction.good"].waitForExistence(timeout: UITestTiming.transition))
    return Self(app: app)
  }

  /// Waits until the inspector shows no threat assessment, as when no detector ran.
  func waitForNoThreatAssessment() -> Bool {
    app.descendants(matching: .any).identified(byPrefix: "threats.").waitForCount(0)
  }

  /// Waits until the latest correction is saved and its Mail action ends with `outcome`.
  func waitForMailAction(_ outcome: MailActionOutcome) -> Bool {
    app.descendants(matching: .any)["correction.status.\(outcome.rawValue)"]
      .waitForExistence(timeout: UITestTiming.transition)
  }

  func markGood() throws {
    app.buttons["correction.good"].click()
    try waitForCorrection("inbox")
  }

  /// Marks the sender unwanted, confirming the warning about its unverified sender.
  func markUnwantedSender() throws {
    try markWithConfirmation("correction.unwantedSender")
  }

  /// Marks this kind of mail from the sender unwanted, confirming the warning about its unverified sender.
  func markUnwantedMarketing() throws {
    try markWithConfirmation("correction.unwantedMarketing")
  }

  func markSpam() throws {
    app.buttons["correction.spam"].click()
    try waitForCorrection("junk")
  }

  private func markWithConfirmation(_ identifier: String) throws {
    app.buttons[identifier].click()
    let confirm = app.buttons["correction.warning.confirm"]
    try #require(confirm.waitForExistence(timeout: UITestTiming.transition))
    confirm.click()
    try waitForCorrection("junk")
  }

  func allowDomain() throws {
    app.menuButtons["correction.domain"].click()
    app.menuItems["correction.domain.allow"].click()
    try waitForCorrection("inbox")
  }

  func undoLatestCorrection() throws {
    let undo = app.buttons["correction.undo"]
    try #require(undo.waitForExistence(timeout: UITestTiming.transition))
    undo.click()
    let confirm = app.buttons["correction.undo.confirm"]
    try #require(confirm.waitForExistence(timeout: UITestTiming.transition))
    confirm.click()
    try #require(undo.waitForNonExistence(timeout: UITestTiming.transition))
  }

  private func waitForCorrection(_ label: String) throws {
    try #require(
      app.staticTexts["correction.label.\(label)"].waitForExistence(
        timeout: UITestTiming.transition
      )
    )
  }
}

/// Rule actions, as each rule row identifies them in `settings.rule.<scope>.<sender>.<action>`.
enum SenderRuleAction: String {
  case allow, block
}

/// The sender rules in the Rules settings tab.
@MainActor
struct RulesScreen {
  private static let address = "newsletter@example.org"
  private static let domain = "example.org"
  let app: XCUIApplication

  static func waitForLanding(in app: XCUIApplication) throws -> Self {
    let add = app.buttons["rules.add"]
    try #require(add.waitForExistence(timeout: UITestTiming.transition))
    try #require(add.waitForEnabled(true))
    return Self(app: app)
  }

  /// Waits until the fixture sender's address rule has `action`.
  func waitForAddressRule(_ action: SenderRuleAction) -> Bool {
    rule("address", Self.address, action).waitForExistence(timeout: UITestTiming.transition)
  }

  /// Waits until the fixture sender's domain rule has `action`.
  func waitForDomainRule(_ action: SenderRuleAction) -> Bool {
    rule("domain", Self.domain, action).waitForExistence(timeout: UITestTiming.transition)
  }

  func waitForNoAddressRule() -> Bool { rules("address", Self.address).waitForCount(0) }

  func waitForNoDomainRule() -> Bool { rules("domain", Self.domain).waitForCount(0) }

  func addAddressRule() throws -> RuleFormScreen {
    app.buttons["rules.add"].click()
    return try RuleFormScreen.waitForLanding(in: app)
  }

  func editAddressRule() throws -> RuleFormScreen {
    let rule = rules("address", Self.address).firstMatch
    try #require(rule.waitForExistence(timeout: UITestTiming.transition))
    rule.click()
    app.buttons["rules.edit"].click()
    return try RuleFormScreen.waitForLanding(in: app)
  }

  /// Switches to the Category Rules list and waits until the fixture domain's rule is listed.
  func waitForCategoryRule(forDomain domain: String = "example.org") -> Bool {
    app.radioGroups["rules.kind"].radioButtons["Category Rules"].click()
    return app.staticTexts["settings.categoryRule.domain.\(domain)"]
      .waitForExistence(timeout: UITestTiming.transition)
  }

  func close() throws -> ActivityScreen {
    app.typeKey("w", modifierFlags: .command)
    return try ActivityScreen.waitForLanding(in: app)
  }

  private func rule(_ scope: String, _ sender: String, _ action: SenderRuleAction) -> XCUIElement {
    app.staticTexts["settings.rule.\(scope).\(sender).\(action.rawValue)"]
  }

  private func rules(_ scope: String, _ sender: String) -> XCUIElementQuery {
    app.staticTexts.identified(byPrefix: "settings.rule.\(scope).\(sender).")
  }
}

/// The sheet that adds or edits one sender rule.
@MainActor
struct RuleFormScreen {
  let app: XCUIApplication

  private var saveButton: XCUIElement { app.buttons["rules.save"] }

  static func waitForLanding(in app: XCUIApplication) throws -> Self {
    try #require(app.textFields["rules.value"].waitForExistence(timeout: UITestTiming.transition))
    return Self(app: app)
  }

  /// Waits until Save is enabled or disabled.
  func waitForSaveEnabled(_ isEnabled: Bool) -> Bool { saveButton.waitForEnabled(isEnabled) }

  func enterAddress(_ address: String) {
    app.textFields["rules.value"].click()
    app.textFields["rules.value"].typeText(address)
  }

  func blockSender() throws {
    app.popUpButtons["rules.action"].click()
    let block = app.menuItems["rules.action.block"]
    try #require(block.waitForExistence(timeout: UITestTiming.transition))
    block.click()
  }

  func save() throws -> RulesScreen {
    saveButton.click()
    try #require(saveButton.waitForNonExistence(timeout: UITestTiming.transition))
    return try RulesScreen.waitForLanding(in: app)
  }
}
