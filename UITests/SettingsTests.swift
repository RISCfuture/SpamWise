import Foundation
import Testing
import XCUIAutomation

/// Leaving dry run, which the app confirms first.
@MainActor
@Suite
struct `Dry run` {
  @Test
  func `Cancelling live filtering keeps dry run on`() throws {
    let settings = try ActivityScreen.launchCorrectionFixture().openGeneralSettings()
    try settings.turnOnDryRun()
    let cancelled = try settings.requestLiveFiltering().cancel()
    try #require(cancelled.waitForDryRun(true))
  }

  @Test
  func `Confirming live filtering from Settings or activity resumes filtering`() throws {
    let settings = try ActivityScreen.launchCorrectionFixture().openGeneralSettings()
    try settings.turnOnDryRun()
    let confirmed = try settings.requestLiveFiltering().confirm()
    try #require(confirmed.waitForDryRun(false))
    try confirmed.turnOnDryRun()
    let activity = try confirmed.close().startFiltering().confirmFromActivity()
    try #require(activity.waitForMode(.filtering))
  }
}

/// Hiding the menu bar item, after which Activity stays reachable.
@MainActor
@Suite
struct `Menu bar item` {
  @Test
  func `Activity reopens from its URL with the menu bar item hidden`() throws {
    let settings = try ActivityScreen.launchCorrectionFixture().openGeneralSettings()
    try settings.hideMenuBarItem()
    let activity = try settings.close()
    try activity.close()
    try #require(activity.reopenFromURL())
  }
}

/// Spamhaus domain lookups, whose terms must be accepted again for each service.
@MainActor
@Suite
struct `Spamhaus settings` {
  @Test
  func `Enabling Spamhaus asks to accept its terms`() throws {
    let evidence = try ActivityScreen.launchCorrectionFixture().openEvidenceSettings()
    try evidence.enableSpamhaus()
    try #require(evidence.waitForTermsNotice(true))
    try evidence.acceptTerms()
    try #require(evidence.waitForTermsNotice(false))
  }

  @Test
  func `Switching to HTTPS resets consent and asks for a query key`() throws {
    let evidence = try ActivityScreen.launchCorrectionFixture().openEvidenceSettings()
    try evidence.enableSpamhaus()
    try evidence.acceptTerms()
    try evidence.selectHTTPS()
    try #require(evidence.waitForQueryKeyField(true))
    try #require(evidence.waitForQueryKeySaveEnabled(false))
    try #require(evidence.waitForTermsAccepted(false))
    try #require(evidence.waitForTermsNotice(true))
  }

  @Test
  func `HTTPS service and consent persist after reopening`() throws {
    let evidence = try ActivityScreen.launchCorrectionFixture().openEvidenceSettings()
    try evidence.enableSpamhaus()
    try evidence.selectHTTPS()
    try evidence.acceptTerms()
    let reopened = try evidence.close().openEvidenceSettings()
    try #require(reopened.waitForQueryKeyField(true))
    try #require(reopened.waitForTermsAccepted(true))
  }

  @Test
  func `Switching back to public DNS resets consent and hides the query key`() throws {
    let evidence = try ActivityScreen.launchCorrectionFixture().openEvidenceSettings()
    try evidence.enableSpamhaus()
    try evidence.selectHTTPS()
    try evidence.acceptTerms()
    try evidence.selectPublicDNS()
    try #require(evidence.waitForQueryKeyField(false))
    try #require(evidence.waitForTermsAccepted(false))
    try #require(evidence.waitForTermsNotice(true))
  }
}
