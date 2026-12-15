import AppIntents
import AppIntentsTesting
import Foundation
import Testing
import XCUIAutomation

@MainActor
struct RegisteredAutomation {
  private let definitions = IntentDefinitions(bundleIdentifier: "codes.tim.SpamWise")

  func preview() -> AnyAppIntent {
    definitions.intents["PreviewSelectedMailIntent"].makeIntent(requestID: UUID().uuidString)
  }

  func correctAsGood() -> AnyAppIntent { correct(as: "inbox") }

  /// A correction to the automation label with raw value `label`, such as `phishing`.
  func correct(as label: String) -> AnyAppIntent {
    definitions.intents["CorrectSelectedMailIntent"].makeIntent(
      label: definitions.enums["AutomationLabel"].makeCase(label),
      requestID: UUID().uuidString
    )
  }

  func reply(to intent: AnyAppIntent) async throws -> [String: String] {
    let result = try await intent.run()
    let text: String = try result.value
    return try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String])
  }

  func status() async throws -> [String: Any] {
    let result = try await definitions.intents["SpamWiseStatusIntent"].makeIntent().run()
    let text: String = try result.value
    return try diagnostics(Data(text.utf8))
  }

  func exportDiagnostics() async throws -> [String: Any] {
    let result = try await definitions.intents["ExportSpamWiseDiagnosticsIntent"].makeIntent().run()
    let file: IntentFile = try result.value
    try #require(file.filename == "SpamWise-diagnostics.json")
    return try diagnostics(file.data)
  }

  private func diagnostics(_ data: Data) throws -> [String: Any] {
    let text = try #require(String(data: data, encoding: .utf8))
    for privateValue in ["newsletter@example.org", "Your weekly digest", "ui-test"] {
      try #require(!text.contains(privateValue))
    }
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }
}
