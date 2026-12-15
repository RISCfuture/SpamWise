import Foundation
import Testing
import XCUIAutomation

/// First-run setup without a provider or Mail permission.
@MainActor
@Suite
struct `Onboarding` {
  @Test
  func `Provider Mail sharing starts off and follows its switch`() throws {
    let credential = try IntroductionScreen.launchOffline().continueSetup()
    try #require(credential.waitForMailSharing(false))
    credential.toggleMailSharing()
    try #require(credential.waitForMailSharing(true))
    credential.toggleMailSharing()
    try #require(credential.waitForMailSharing(false))
  }

  @Test
  func `Mail step reports denied permission`() throws {
    let mail = try IntroductionScreen.launchOffline().continueSetup().continueSetup()
    mail.checkMailPermission()
    try #require(mail.waitForPermissionDenied())
  }

  @Test
  func `Setup preference applies in Settings`() throws {
    let mail = try IntroductionScreen.launchOffline().continueSetup().continueSetup()
    let preferences = try mail.continueSetup()
    try #require(preferences.waitForChoice(.flag, for: "promotion"))
    preferences.choose(.junk, for: "promotion")
    let settings = try preferences.continueSetup().continueSetup().finish()
      .openPreferencesSettings()
    try #require(settings.waitForChoice(.junk, for: "promotion"))
  }

  @Test
  func `Training step offers folder creation and can be skipped`() throws {
    let mail = try IntroductionScreen.launchOffline().continueSetup().continueSetup()
    let training = try mail.continueSetup().continueSetup()
    try #require(training.waitForCreationOffer())
    _ = try training.continueSetup().finish()
  }

  @Test
  func `Finishing without Mail permission shows Mail not authorized`() throws {
    let activity = try IntroductionScreen.launchOffline().completeOfflineSetup()
    try #require(activity.waitForMode(.mailNotAuthorized))
  }

  @Test
  func `Dry run stays on and locked without Mail permission`() throws {
    let settings = try IntroductionScreen.launchOffline().completeOfflineSetup()
      .openGeneralSettings()
    try #require(settings.waitForDryRun(true))
    try #require(settings.waitForDryRunChangeable(false))
  }

  @Test
  func `Settings Mail check reports denied permission`() throws {
    let settings = try IntroductionScreen.launchOffline().completeOfflineSetup()
      .openGeneralSettings()
    settings.checkMailConnection()
    try #require(settings.waitForMailPermissionDenied())
  }

  @Test
  func `Pausing shows paused mode`() throws {
    let activity = try IntroductionScreen.launchOffline().completeOfflineSetup()
    activity.pause()
    try #require(activity.waitForMode(.paused))
  }
}
