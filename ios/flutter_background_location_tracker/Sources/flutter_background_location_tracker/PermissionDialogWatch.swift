import UIKit

/// Notices the end of an iOS permission dialog.
///
/// iOS calls an app back when an answer changes something. "Keep Only While
/// Using" changes nothing, nor does a dialog that closes without an answer,
/// and sometimes no dialog appears at all. But a dialog always takes the app
/// out of the active state and gives it back. Used on the main thread.
final class PermissionDialogWatch {
  /// How long a dialog may take to appear, on a slow phone too: an answer sent
  /// before the dialog would count as a refusal.
  static let appearLimit: TimeInterval = 5
  /// For the Always question, which iOS shows once and then silently never
  /// again.
  static let repeatedQuestionLimit: TimeInterval = 2
  /// Lets the answer itself arrive first, if there is one.
  static let closedDelay: TimeInterval = 0.5

  private let center: NotificationCenter
  /// Whether something lies over the app.
  private let isCovered: () -> Bool
  private var observers: [NSObjectProtocol] = []
  /// Rotates with every watch, so a late timer of an earlier one does nothing.
  private var number = 0
  private var dialogShown = false

  static func appIsCovered() -> Bool { UIApplication.shared.applicationState == .inactive }

  init(center: NotificationCenter, isCovered: @escaping () -> Bool) {
    self.center = center
    self.isCovered = isCovered
  }

  deinit {
    observers.forEach(center.removeObserver)
  }

  /// Calls `closed` once: when the dialog has closed, or when none appeared.
  func begin(appearLimit: TimeInterval = appearLimit, _ closed: @escaping () -> Void) {
    end()
    let current = number
    let finish = { [weak self] (delay: TimeInterval) in
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
        guard let self, self.number == current else { return }
        self.end()
        closed()
      }
    }
    observers = [
      center.addObserver(
        forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in self?.dialogShown = true },
      center.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
      ) { [weak self] _ in
        if self?.dialogShown == true { finish(Self.closedDelay) }
      },
    ]
    DispatchQueue.main.asyncAfter(deadline: .now() + appearLimit) { [weak self] in
      guard let self, self.number == current, !self.dialogShown else { return }
      if self.isCovered() {
        // The dialog followed an earlier one before the app was active again.
        self.dialogShown = true
      } else {
        finish(0)
      }
    }
  }

  /// Stops watching; the answer arrived another way.
  func end() {
    number += 1
    dialogShown = false
    observers.forEach(center.removeObserver)
    observers = []
  }
}
