import Foundation
import Testing
import XCUIAutomation

/// The General settings tab.
@MainActor
struct GeneralSettingsScreen {
  let app: XCUIApplication

  private var dryRunToggle: XCUIElement { app.switches["settings.dryRun"] }

  static func waitForLanding(in app: XCUIApplication) throws -> Self {
    try #require(
      app.switches["settings.dryRun"].waitForExistence(timeout: UITestTiming.transition)
    )
    return Self(app: app)
  }

  /// Waits until dry run is on or off.
  func waitForDryRun(_ isOn: Bool) -> Bool { dryRunToggle.waitForSwitch(isOn) }

  /// Waits until the dry-run switch can or can't be changed.
  func waitForDryRunChangeable(_ isChangeable: Bool) -> Bool {
    dryRunToggle.waitForEnabled(isChangeable)
  }

  /// Waits for the status that reports Mail permission as denied.
  func waitForMailPermissionDenied() -> Bool {
    app.staticTexts["settings.mailPermissionDenied"].waitForExistence(
      timeout: UITestTiming.transition
    )
  }

  /// Turns dry run on, which needs no confirmation.
  func turnOnDryRun() throws {
    dryRunToggle.click()
    try #require(waitForDryRun(true))
  }

  func checkMailConnection() { app.buttons["settings.checkMail"].click() }

  /// Turns off the menu bar item.
  func hideMenuBarItem() throws {
    let toggle = app.switches["settings.menuBar"]
    toggle.click()
    try #require(toggle.waitForSwitch(false))
  }

  /// Asks to turn dry run off, which the app confirms first.
  func requestLiveFiltering() throws -> LiveFilteringConfirmation {
    dryRunToggle.click()
    return try LiveFilteringConfirmation.waitForLanding(in: app)
  }

  func close() throws -> ActivityScreen {
    app.typeKey("w", modifierFlags: .command)
    return try ActivityScreen.waitForLanding(in: app)
  }
}

/// The confirmation shown before dry run turns off.
@MainActor
struct LiveFilteringConfirmation {
  let app: XCUIApplication

  private var confirmButton: XCUIElement { app.buttons["settings.dryRun.confirm"] }

  static func waitForLanding(in app: XCUIApplication) throws -> Self {
    try #require(
      app.buttons["settings.dryRun.confirm"].waitForExistence(timeout: UITestTiming.transition)
    )
    return Self(app: app)
  }

  func cancel() throws -> GeneralSettingsScreen {
    app.buttons["settings.dryRun.cancel"].click()
    return try dismissed()
  }

  func confirm() throws -> GeneralSettingsScreen {
    confirmButton.click()
    return try dismissed()
  }

  /// Confirms a request made from the Activity window.
  func confirmFromActivity() throws -> ActivityScreen {
    confirmButton.click()
    try #require(confirmButton.waitForNonExistence(timeout: UITestTiming.transition))
    return try ActivityScreen.waitForLanding(in: app)
  }

  private func dismissed() throws -> GeneralSettingsScreen {
    try #require(confirmButton.waitForNonExistence(timeout: UITestTiming.transition))
    return try GeneralSettingsScreen.waitForLanding(in: app)
  }
}
