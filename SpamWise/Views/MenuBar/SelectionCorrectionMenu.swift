import SwiftUI
import SpamWiseCore

/**
 The menu bar’s corrections for the messages selected in Mail.

 Corrections run without bringing Activity forward: the menu shows their progress and outcome,
 and opens the results only when the user asks or a choice is needed.
 */
struct SelectionCorrectionMenu: View {
  let corrections: CorrectionsModel
  let canActOnMail: Bool
  /// Shows a sheet in the Activity window.
  let show: (ActivitySheet) -> Void

  private var canCorrect: Bool {
    canActOnMail && !corrections.selection.isBusy && corrections.pendingSelection == nil
  }

  var body: some View {
    Section("Selected messages in Mail") {
      SelectionCorrectionStatus(corrections: corrections, show: show)
      Group {
        ForEach(CorrectionIntent.allCases, id: \.self) { intent in
          Button(intent.correctionTitle) { correct(intent) }
        }
        Menu("Correct Senders’ Domains") {
          Button("Allow Senders’ Domains") { correct(.good, scope: .domain) }
          Button("Block Senders’ Domains") { correct(.unwantedSender, scope: .domain) }
        }
      }
      .disabled(!canCorrect)
    }
  }

  private func correct(_ intent: CorrectionIntent, scope: RuleScope = .address) {
    corrections.correctSelection(intent, scope: scope) { show(.selectionCorrections) }
  }
}

/// The running or latest selected-message correction, as menu items.
private struct SelectionCorrectionStatus: View {
  let corrections: CorrectionsModel
  let show: (ActivitySheet) -> Void

  var body: some View {
    if let progress = corrections.selectionProgress {
      Text(progress.localizedDescription)
      Button("Stop Correcting") { corrections.cancelSelection() }.disabled(!progress.canStop)
    } else if corrections.pendingSelection != nil {
      Button("Confirm Unverified Senders…") { show(.selectionCorrections) }
    } else if let summary = corrections.selectionSummary {
      Text(summary)
      Button("Show Correction Results…") { show(.selectionCorrections) }
    }
  }
}

#Preview("Ready") { SelectionCorrectionMenuPreview(model: PreviewHelper.model()) }
#Preview("Mail unavailable") {
  SelectionCorrectionMenuPreview(model: PreviewHelper.model(), canActOnMail: false)
}
#Preview("Correcting") {
  let model = PreviewHelper.model()
  model.corrections.preview(
    results: PreviewHelper.selectionResults,
    progress: CorrectionProgress(completed: 2, total: 6, started: 4)
  )
  return SelectionCorrectionMenuPreview(model: model)
}
#Preview("Unverified senders") {
  let model = PreviewHelper.model()
  model.corrections.preview(results: [], pending: PreviewHelper.unverifiedSelection)
  return SelectionCorrectionMenuPreview(model: model)
}

/// The selected-message corrections, as the menu bar menu lists them.
private struct SelectionCorrectionMenuPreview: View {
  let model: AppModel
  var canActOnMail = true

  var body: some View {
    Form {
      SelectionCorrectionMenu(
        corrections: model.corrections,
        canActOnMail: canActOnMail,
        show: model.router.present
      )
    }
    .formStyle(.grouped)
  }
}
