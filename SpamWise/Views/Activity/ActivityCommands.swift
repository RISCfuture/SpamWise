import SwiftUI
import SpamWiseCore

extension FocusedValues {
  /// The decision selected in the Activity window.
  @Entry var selectedDecision: DecisionRecord?
}

/// The Filtering, View and Tools menu commands that mirror the Activity toolbar and inspector.
struct ActivityCommands: Commands {
  let model: AppModel

  var body: some Commands {
    CommandMenu("Filtering") {
      FilteringMenuItems(model: model)
    }
    CommandGroup(after: .toolbar) {
      ViewMenuItems(model: model)
    }
    CommandMenu("Tools") {
      ToolsMenuItems(model: model)
    }
  }
}

/// Opens the Activity window and presents `sheet` in it.
@MainActor
private func show(
  _ sheet: ActivitySheet,
  router: ActivityRouter,
  openWindow: OpenWindowAction
) {
  openWindow(id: "activity")
  router.present(sheet)
}

private struct FilteringMenuItems: View {
  let model: AppModel
  @FocusedValue(\.selectedDecision)
  private var selected
  @Environment(\.openWindow)
  private var openWindow
  @Environment(\.openSettings)
  private var openSettings

  var body: some View {
    LeaveDryRunButton(
      state: model.scanning.filteringState,
      transport: model.shared.settings.advancedOptions.transport,
      canStartFiltering: model.router.canConfirmLiveFiltering
    ) {
      openWindow(id: "activity")
      model.router.confirmLiveFiltering()
    } checkConnection: {
      showConnectionCheck(preferences: model.services.preferences, openSettings: openSettings)
    }
    PauseFilteringButton(settings: model.settings, paused: model.shared.settings.paused)
      .disabled(!model.canCorrectMail)
    ActivityActionButton(action: .dryRun) {
      openWindow(id: "activity")
      model.scanning.previewRecent()
    }
    .disabled(!model.canCorrectMail)
    ForEach([ActivityAction.digest, .junkReview], id: \.self) { action in
      ActivityActionButton(action: action) {
        if let sheet = action.sheet { show(sheet, router: model.router, openWindow: openWindow) }
      }
      .disabled(!model.shared.settings.onboardingComplete)
    }
    Divider()
    SelectedDecisionCorrections(
      corrections: model.corrections,
      router: model.router,
      selected: selected
    )
    if let selected, selected.isRetryable {
      Button("Classify Again") {
        model.router.showsInspector = true
        model.corrections.retryClassification(selected)
      }
      .disabled(!model.corrections.canRetry(selected))
    }
  }
}

/**
 Corrects the decision selected in Activity, with shortcuts for the most common corrections.

 Each correction shows the inspector, where its status and any confirmation it needs appear.
 */
private struct SelectedDecisionCorrections: View {
  let corrections: CorrectionsModel
  let router: ActivityRouter
  let selected: DecisionRecord?

  var body: some View {
    ForEach(CorrectionIntent.allCases, id: \.self) { intent in
      Button(intent.correctionTitle) {
        guard let selected else { return }
        router.showsInspector = true
        corrections.correct(selected, intent: intent)
      }
      .keyboardShortcut(intent.shortcut)
      .disabled(selected.map { !corrections.canCorrect($0) } ?? true)
    }
  }
}

private struct ViewMenuItems: View {
  let model: AppModel
  @Environment(\.openWindow)
  private var openWindow

  var body: some View {
    InspectorToggle(router: model.router)
      .keyboardShortcut("i", modifiers: [.command, .option])
    ActivityActionButton(action: .statistics) {
      show(.statistics, router: model.router, openWindow: openWindow)
    }
    .disabled(!model.shared.settings.onboardingComplete)
  }
}

private struct ToolsMenuItems: View {
  let model: AppModel
  @Environment(\.openWindow)
  private var openWindow

  var body: some View {
    Button("Reviewed Messages") { show(.corpus, router: model.router, openWindow: openWindow) }
      .disabled(!model.shared.settings.onboardingComplete)
    Button("Configuration History") {
      show(.audit, router: model.router, openWindow: openWindow)
    }
    .disabled(!model.shared.settings.onboardingComplete)
  }
}

#Preview("Menu items") { ActivityMenuItemsPreview(model: PreviewHelper.model()) }
#Preview("Menu items during setup") {
  ActivityMenuItemsPreview(model: PreviewHelper.model(onboarding: true))
}

/// The Filtering, View and Tools menu items, one section per menu.
private struct ActivityMenuItemsPreview: View {
  let model: AppModel

  var body: some View {
    Form {
      Section { FilteringMenuItems(model: model) }
      Section { ViewMenuItems(model: model) }
      Section { ToolsMenuItems(model: model) }
    }
    .formStyle(.grouped)
  }
}
