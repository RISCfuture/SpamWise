import Foundation
import Testing
import XCUIAutomation

/// App Intents run through the registered signed app, against its automation fixture.
@MainActor
@Suite(
  .enabled(
    if: ProcessInfo.processInfo.environment["SPAMWISE_INTENTS_TEST"] == "1",
    "Requires the current signed app to be indexed by macOS App Intents."
  )
)
struct `Registered automation` {
  private let automation = RegisteredAutomation()

  init() throws {
    _ = try #require(
      ProcessInfo.processInfo.environment[UITestApplication.registeredAppPathVariable],
      "Pass the registered signed fixture app path so UI and intents use the same process."
    )
  }

  @Test
  func `Status reports the validated live fixture`() async throws {
    _ = try ActivityScreen.launchCorrectionFixture(automation: true)
    let diagnostics = try await automation.status()
    try #require(diagnostics["dryRun"] as? Bool == false)
    try #require(diagnostics["validatedAccountCount"] as? Int == 1)
  }

  @Test
  func `Replayed requests return their first reply and record once`() async throws {
    _ = try ActivityScreen.launchCorrectionFixture(automation: true)
    let preview = automation.preview()
    let firstPreview = try await automation.reply(to: preview)
    try #require(firstPreview["label"] == "junk")
    try #require(firstPreview["action"] == "moveToJunk")
    try #require(firstPreview["outcome"] == "dryRun")
    let repeatedPreview = try await automation.reply(to: preview)
    try #require(repeatedPreview == firstPreview)

    let correction = automation.correctAsGood()
    let firstCorrection = try await automation.reply(to: correction)
    try #require(firstCorrection["label"] == "inbox")
    try #require(firstCorrection["action"] == "moveToInbox")
    try #require(firstCorrection["outcome"] == "failed")
    let repeatedCorrection = try await automation.reply(to: correction)
    try #require(repeatedCorrection == firstCorrection)

    let status = try await automation.status()
    try #require(
      status["outcomes"] as? [String: Int] == ["dryRun": 2, "failed": 1, "noAction": 1]
    )
  }

  @Test
  func `Correction intent saves an address allow rule`() async throws {
    let activity = try ActivityScreen.launchCorrectionFixture(automation: true)
    _ = try await automation.reply(to: automation.correctAsGood())
    let rules = try activity.openRulesSettings()
    try #require(rules.waitForAddressRule(.allow))
    try #require(rules.waitForNoDomainRule())
  }

  @Test
  func `Phishing intent saves no sender rule`() async throws {
    let activity = try ActivityScreen.launchCorrectionFixture(automation: true)
    let reply = try await automation.reply(to: automation.correct(as: "phishing"))
    try #require(reply["label"] == "junk")
    let rules = try activity.openRulesSettings()
    try #require(rules.waitForNoAddressRule())
    try #require(rules.waitForNoDomainRule())
  }

  @Test
  func `Exported diagnostics match status`() async throws {
    _ = try ActivityScreen.launchCorrectionFixture(automation: true)
    let status = try await automation.status()
    let exported = try await automation.exportDiagnostics()
    let exportedData = try JSONSerialization.data(withJSONObject: exported, options: .sortedKeys)
    let statusData = try JSONSerialization.data(withJSONObject: status, options: .sortedKeys)
    try #require(exportedData == statusData)
  }
}
