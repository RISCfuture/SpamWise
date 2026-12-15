import Foundation
import Testing
import XCUIAutomation

/// Corrections of the fixture's recorded Junk decision while every Mail action fails.
@MainActor
@Suite
struct `Corrections` {
  @Test
  func `Statistics count the recorded decision and hide the selection from corrections`() throws {
    let activity = try ActivityScreen.launchCorrectionFixture()
    _ = try activity.openFixture()
    let offered = try activity.canMarkSelectionAsUnwantedSender()
    try #require(offered)
    let statistics = try activity.openStatistics()
    try #require(statistics.waitForDecisionCount(1))
    let stillOffered = try activity.canMarkSelectionAsUnwantedSender()
    try #require(!stillOffered)
  }

  @Test
  func `Inspector omits threat assessment when no detector ran`() throws {
    let detail = try ActivityScreen.launchCorrectionFixture().openFixture()
    try #require(detail.waitForNoThreatAssessment())
  }

  @Test
  func `Good correction saves allow rule despite failed Mail action`() throws {
    let activity = try ActivityScreen.launchCorrectionFixture()
    let detail = try activity.openFixture()
    try detail.markGood()
    try #require(detail.waitForMailAction(.failed))
    let rules = try activity.openRulesSettings()
    try #require(rules.waitForAddressRule(.allow))
    try #require(rules.waitForNoDomainRule())
  }

  @Test
  func `Unwanted sender correction replaces allow rule with block`() throws {
    let activity = try ActivityScreen.launchCorrectionFixture()
    let detail = try activity.openFixture()
    try detail.markGood()
    try detail.markUnwantedSender()
    try #require(detail.waitForMailAction(.failed))
    let rules = try activity.openRulesSettings()
    try #require(rules.waitForAddressRule(.block))
    try #require(rules.waitForNoDomainRule())
  }

  @Test
  func `Domain correction replaces the contradicting address rule`() throws {
    let activity = try ActivityScreen.launchCorrectionFixture()
    let detail = try activity.openFixture()
    try detail.markUnwantedSender()
    try detail.allowDomain()
    try #require(detail.waitForMailAction(.failed))
    let rules = try activity.openRulesSettings()
    try #require(rules.waitForNoAddressRule())
    try #require(rules.waitForDomainRule(.allow))
  }

  @Test
  func `Domain correction keeps an agreeing address rule`() throws {
    let activity = try ActivityScreen.launchCorrectionFixture()
    let detail = try activity.openFixture()
    try detail.markGood()
    try detail.allowDomain()
    try #require(detail.waitForMailAction(.failed))
    let rules = try activity.openRulesSettings()
    try #require(rules.waitForAddressRule(.allow))
    try #require(rules.waitForDomainRule(.allow))
  }

  @Test
  func `Unwanted marketing correction keeps unverified senders rules and lists its category rule`()
    throws
  {
    let activity = try ActivityScreen.launchCorrectionFixture()
    let detail = try activity.openFixture()
    try detail.markGood()
    try detail.allowDomain()
    try detail.markUnwantedMarketing()
    try #require(detail.waitForMailAction(.failed))
    let rules = try activity.openRulesSettings()
    try #require(rules.waitForAddressRule(.allow))
    try #require(rules.waitForDomainRule(.allow))
    try #require(rules.waitForCategoryRule())
  }

  @Test
  func `Undo restores rules from before the latest correction`() throws {
    let activity = try ActivityScreen.launchCorrectionFixture()
    let detail = try activity.openFixture()
    try detail.markUnwantedSender()
    try detail.markGood()
    try detail.undoLatestCorrection()
    try #require(activity.openRulesSettings().waitForAddressRule(.block))
  }

  @Test
  func `Forgetting reviewed message keeps its sender rule`() throws {
    let activity = try ActivityScreen.launchCorrectionFixture()
    try activity.openFixture().markUnwantedSender()
    let corpus = try activity.openCorpus()
    try #require(corpus.waitForLabelCount(1))
    try corpus.forgetFirstExample()
    try #require(corpus.waitForLabelCount(0))
    try #require(corpus.close().openRulesSettings().waitForAddressRule(.block))
  }
}

/// Sender rules added and edited by hand in the Rules settings tab.
@MainActor
@Suite
struct `Sender rule editing` {
  @Test
  func `New rule needs an address and allows by sender`() throws {
    let rules = try ActivityScreen.launchCorrectionFixture().openRulesSettings()
    let form = try rules.addAddressRule()
    try #require(form.waitForSaveEnabled(false))
    form.enterAddress("newsletter@example.org")
    try #require(form.save().waitForAddressRule(.allow))
  }

  @Test
  func `Editing rule can block the sender`() throws {
    let rules = try ActivityScreen.launchCorrectionFixture().openRulesSettings()
    let form = try rules.addAddressRule()
    form.enterAddress("newsletter@example.org")
    let edited = try form.save().editAddressRule()
    try edited.blockSender()
    try #require(edited.save().waitForAddressRule(.block))
  }
}
