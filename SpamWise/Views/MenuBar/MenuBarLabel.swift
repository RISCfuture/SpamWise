import AppKit
import SwiftUI

/**
 The menu bar item's template symbol and title, which follow the filtering state.

 The menu bar shows only the symbol; VoiceOver speaks the title, which names the state. While
 SpamWise classifies mail, the symbol is a pair of turning arrows, still under Reduce Motion.
 */
struct MenuBarLabel: View {
  private static let preferenceKey = "menuBar.isShown"
  private static let spinnerSymbol = "arrow.triangle.2.circlepath"
  private static let spinnerFrames = 12
  private static let spinnerFrameInterval: Duration = .milliseconds(100)
  let scanning: ScanCoordinator
  @Environment(\.accessibilityReduceMotion)
  private var reduceMotion
  @State private var spinnerFrame = 0

  private var isSpinning: Bool {
    scanning.isProcessing && !scanning.filteringState.needsAttention
  }
  private var turns: Bool { isSpinning && !reduceMotion }

  var body: some View {
    let state = scanning.filteringState
    let title =
      isSpinning
      ? String(localized: "SpamWise: Checking mail")
      : String(localized: "SpamWise: \(state.localizedTitle)")
    Label {
      Text(title)
    } icon: {
      Image(nsImage: icon(for: state, describedAs: title))
    }
    .task(id: turns) {
      while turns {
        do { try await Task.sleep(for: Self.spinnerFrameInterval) } catch { return }
        spinnerFrame = (spinnerFrame + 1) % Self.spinnerFrames
      }
    }
  }

  /// The status item takes its accessibility name from the image, so the symbol carries the title.
  private static func symbol(_ name: String, describedAs title: String) -> NSImage {
    NSImage(systemSymbolName: name, accessibilityDescription: title) ?? NSImage()
  }

  /// The symbol turned about its center as a template image, for one frame of the spinner.
  private static func symbol(
    _ name: String,
    describedAs title: String,
    turnedCounterclockwiseBy radians: Double
  ) -> NSImage {
    let symbol = symbol(name, describedAs: title)
    guard radians != 0 else { return symbol }
    let turned = NSImage(size: symbol.size, flipped: false) { rect in
      guard let context = NSGraphicsContext.current?.cgContext else { return false }
      context.translateBy(x: rect.midX, y: rect.midY)
      context.rotate(by: radians)
      context.translateBy(x: -rect.midX, y: -rect.midY)
      symbol.draw(in: rect)
      return true
    }
    turned.isTemplate = true
    turned.accessibilityDescription = title
    return turned
  }

  /// Whether the menu bar item is shown, an interface preference of this Mac that starts on.
  static func isShown(in preferences: UserDefaults) -> AppStorage<Bool> {
    AppStorage(wrappedValue: true, preferenceKey, store: preferences)
  }

  private func icon(for state: FilteringState, describedAs title: String) -> NSImage {
    guard isSpinning else { return Self.symbol(state.menuBarSymbol, describedAs: title) }
    let angle = turns ? Double(spinnerFrame) / Double(Self.spinnerFrames) * 2 * .pi : 0
    return Self.symbol(Self.spinnerSymbol, describedAs: title, turnedCounterclockwiseBy: angle)
  }
}

extension FilteringState {
  /// The SF Symbol the menu bar shows: a shield while filtering, an envelope while mail stays
  /// unchanged, a pause symbol while paused, and a warning when the state needs attention.
  fileprivate var menuBarSymbol: String {
    guard !needsAttention else { return "exclamationmark.triangle" }
    return switch self {
      case .filtering: "envelope.badge.shield.half.filled"
      case .paused: "pause.circle"
      default: "envelope"
    }
  }
}

#Preview("Menu bar item") {
  MenuBarLabel(scanning: PreviewHelper.model().scanning).padding()
}
#Preview("Menu bar item, paused") {
  MenuBarLabel(scanning: PreviewHelper.model(paused: true).scanning).padding()
}
#Preview("Menu bar item, setup unfinished") {
  MenuBarLabel(scanning: PreviewHelper.model(onboarding: true).scanning).padding()
}
