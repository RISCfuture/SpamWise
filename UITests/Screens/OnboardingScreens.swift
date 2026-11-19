import XCTest

@MainActor
struct IntroductionScreen {
  let app: XCUIApplication

  /// Launches first-run setup with isolated storage and a Mail connection that is always denied.
  static func launchOffline() -> Self {
    let app = UITestApplication.launch(arguments: ["--ui-testing"])
    XCTAssertTrue(app.staticTexts["setup.intro"].waitForExistence(timeout: UITestTiming.launch))
    return Self(app: app)
  }

  func continueSetup() -> CredentialScreen {
    app.buttons["setup.continue"].click()
    return CredentialScreen.waitForLanding(in: app)
  }

  /// Goes through every setup step without a provider or Mail permission.
  func completeOfflineSetup() -> ActivityScreen {
    let mail = continueSetup().continueSetup()
    mail.checkMailPermission()
    XCTAssertTrue(mail.waitForPermissionDenied())
    return mail.continueSetup().continueSetup().continueSetup().finish()
  }
}

@MainActor
struct CredentialScreen {
  let app: XCUIApplication

  private var consent: XCUIElement { app.switches["provider.consent"] }

  static func waitForLanding(in app: XCUIApplication) -> Self {
    XCTAssertTrue(
      app.secureTextFields["setup.key"].waitForExistence(timeout: UITestTiming.transition)
    )
    return Self(app: app)
  }

  /// Waits until the provider mail-sharing switch is on or off.
  func waitForMailSharing(_ isOn: Bool) -> Bool { consent.waitForSwitch(isOn) }

  func toggleMailSharing() { consent.click() }

  func continueSetup() -> MailSetupScreen {
    app.buttons["setup.continue"].click()
    return MailSetupScreen.waitForLanding(in: app)
  }
}

@MainActor
struct MailSetupScreen {
  let app: XCUIApplication

  static func waitForLanding(in app: XCUIApplication) -> Self {
    XCTAssertTrue(app.buttons["mail.check"].waitForExistence(timeout: UITestTiming.transition))
    return Self(app: app)
  }

  func checkMailPermission() { app.buttons["mail.check"].click() }

  /// Waits for the status that reports Mail permission as denied.
  func waitForPermissionDenied() -> Bool {
    app.staticTexts["mail.permissionDenied"].waitForExistence(timeout: UITestTiming.transition)
  }

  func continueSetup() -> CategoryPreferencesScreen {
    app.buttons["setup.continue"].click()
    return CategoryPreferencesScreen.waitForLanding(in: app)
  }
}

/// A graymail preference, in the order its segmented control shows it.
enum GraymailChoice: Int { case keep, flag, junk }

/// The choice for each kind of graymail, in setup or in Settings → Mail Choices.
@MainActor
struct CategoryPreferencesScreen {
  let app: XCUIApplication

  static func waitForLanding(in app: XCUIApplication) -> Self {
    XCTAssertTrue(
      app.radioGroups["preferences.promotion"].waitForExistence(timeout: UITestTiming.transition)
    )
    return Self(app: app)
  }

  private func segment(_ choice: GraymailChoice, for category: String) -> XCUIElement {
    app.radioGroups["preferences.\(category)"].radioButtons.element(boundBy: choice.rawValue)
  }

  func choose(_ choice: GraymailChoice, for category: String) {
    segment(choice, for: category).click()
  }

  /// Waits until `choice` is selected for `category`.
  func waitForChoice(_ choice: GraymailChoice, for category: String) -> Bool {
    segment(choice, for: category).waitForSelection()
  }

  func continueSetup() -> TrainingSetupScreen {
    app.buttons["setup.continue"].click()
    return TrainingSetupScreen.waitForLanding(in: app)
  }
}

/// The step that offers to create the training folders; it can be skipped.
@MainActor
struct TrainingSetupScreen {
  let app: XCUIApplication

  /// Whether the step offers to create folders for any account.
  var offersCreation: Bool {
    app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'training.create.'"))
      .firstMatch.exists
  }

  static func waitForLanding(in app: XCUIApplication) -> Self {
    XCTAssertTrue(
      app.staticTexts["setup.training"].waitForExistence(timeout: UITestTiming.transition)
    )
    return Self(app: app)
  }

  /// Waits for the notice that no Mail account is connected to create folders in.
  func waitForNoAccountsNotice() -> Bool {
    app.staticTexts["training.noAccounts"].waitForExistence(timeout: UITestTiming.transition)
  }

  func continueSetup() -> FinishSetupScreen {
    app.buttons["setup.continue"].click()
    return FinishSetupScreen.waitForLanding(in: app)
  }
}

@MainActor
struct FinishSetupScreen {
  let app: XCUIApplication

  static func waitForLanding(in app: XCUIApplication) -> Self {
    XCTAssertTrue(app.buttons["setup.finish"].waitForExistence(timeout: UITestTiming.transition))
    return Self(app: app)
  }

  func finish() -> ActivityScreen {
    app.buttons["setup.finish"].click()
    return ActivityScreen.waitForLanding(in: app)
  }
}
