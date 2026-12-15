import Foundation
import Testing
import XCUIAutomation

/// The filtering states the Activity footer identifies as `activity.mode.<state>`.
enum FilteringMode: String {
  case filtering, paused, mailNotAuthorized
}

@MainActor
struct ActivityScreen {
  private static let fixtureSubject = "activity.subject.00000000-0000-0000-0000-000000000001"
  let app: XCUIApplication

  /**
   Launches Activity with one recorded Junk decision, isolated storage and a denied Mail
   connection.

   - Parameter automation: Whether Mail instead returns one synthetic selected message, for
     App Intents.
   */
  static func launchCorrectionFixture(automation: Bool = false) throws -> Self {
    let app = UITestApplication.launch(
      arguments: ["--ui-testing", "--ui-corrections"] + (automation ? ["--ui-automation"] : [])
    )
    try #require(modes(in: app).firstMatch.waitForExistence(timeout: UITestTiming.launch))
    return Self(app: app)
  }

  static func waitForLanding(in app: XCUIApplication) throws -> Self {
    try #require(modes(in: app).firstMatch.waitForExistence(timeout: UITestTiming.transition))
    return Self(app: app)
  }

  private static func modes(in app: XCUIApplication) -> XCUIElementQuery {
    app.descendants(matching: .any).identified(byPrefix: "activity.mode.")
  }

  /// Waits until the footer shows `mode`.
  func waitForMode(_ mode: FilteringMode) -> Bool {
    app.descendants(matching: .any)["activity.mode.\(mode.rawValue)"]
      .waitForExistence(timeout: UITestTiming.transition)
  }

  func openFixture() throws -> DecisionScreen {
    let subject = app.staticTexts[Self.fixtureSubject]
    try #require(subject.waitForExistence(timeout: UITestTiming.transition))
    subject.click()
    return try DecisionScreen.waitForLanding(in: app)
  }

  func openRulesSettings() throws -> RulesScreen {
    try openSettingsPane("Rules")
    return try RulesScreen.waitForLanding(in: app)
  }

  func openGeneralSettings() throws -> GeneralSettingsScreen {
    try openSettingsPane("General")
    return try GeneralSettingsScreen.waitForLanding(in: app)
  }

  func openPreferencesSettings() throws -> CategoryPreferencesScreen {
    try openSettingsPane("Mail Choices")
    return try CategoryPreferencesScreen.waitForLanding(in: app)
  }

  func openEvidenceSettings() throws -> EvidenceScreen {
    try openSettingsPane("Advanced")
    return try EvidenceScreen.waitForLanding(in: app)
  }

  func openStatistics() throws -> StatisticsScreen {
    app.buttons["activity.statistics"].click()
    return try StatisticsScreen.waitForLanding(in: app)
  }

  func openCorpus() throws -> CorpusScreen {
    openMenuItem("Reviewed Messages", in: "Tools").click()
    return try CorpusScreen.waitForLanding(in: app)
  }

  /// Opens the menu bar menu titled `menu` and returns its item titled `title`. Main-menu items
  /// don't carry SwiftUI's accessibility identifiers, so both are found by localized title.
  private func openMenuItem(_ title: String, in menu: String) -> XCUIElement {
    let menuBarItem = app.menuBars.menuBarItems[AppText.localized(menu)]
    menuBarItem.click()
    return menuBarItem.menuItems[AppText.localized(title)]
  }

  func pause() { app.buttons["activity.pause"].click() }

  /// Closes the Activity window, which leaves SpamWise running.
  func close() throws {
    app.typeKey("w", modifierFlags: .command)
    try #require(
      Self.modes(in: app).firstMatch.waitForNonExistence(timeout: UITestTiming.transition)
    )
  }

  /// Opens `spamwise://activity` and waits until the Activity window shows.
  func reopenFromURL() -> Bool {
    app.open(URL(string: "spamwise://activity")!)
    return Self.modes(in: app).firstMatch.waitForExistence(timeout: UITestTiming.transition)
  }

  /// Whether the Filtering menu offers to mark the selected decision as an Unwanted Sender.
  func canMarkSelectionAsUnwantedSender() throws -> Bool {
    let item = openMenuItem("Mark as Unwanted Sender", in: "Filtering")
    try #require(item.waitForExistence(timeout: UITestTiming.transition))
    defer { app.typeKey(.escape, modifierFlags: []) }
    return item.isEnabled
  }

  /// Asks, from the footer, to leave dry run, which the app confirms first.
  func startFiltering() throws -> LiveFilteringConfirmation {
    let button = app.buttons["activity.startFiltering"]
    try #require(button.waitForExistence(timeout: UITestTiming.transition))
    button.click()
    return try LiveFilteringConfirmation.waitForLanding(in: app)
  }

  /// Opens Settings on the tab titled by `titleKey`.
  private func openSettingsPane(_ titleKey: String) throws {
    app.typeKey(",", modifierFlags: .command)
    // Native Settings tabs expose only their titles, not SwiftUI accessibility identifiers.
    let tab = app.toolbars.buttons[AppText.localized(titleKey)]
    try #require(tab.waitForExistence(timeout: UITestTiming.transition))
    tab.click()
  }
}
