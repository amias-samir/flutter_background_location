import Foundation
import UserNotifications

/// What the user is told when a recording ends or stops without them.
///
/// Each text is its own key in the host app's `Localizable.strings`, so a host
/// translates it there; without a translation it appears in English.
enum RecordingNotice: Equatable {
  /// Scheduled ahead of time, see ``RecordingNotifier``.
  case mayHaveStopped
  /// The route waits for access to the location (a ``CaptureBlocker`` code).
  case waiting(String)
  /// The app was swiped away; iOS starts nothing again after that.
  case appClosed
  case storageFull
  /// Fixes could not be stored for another reason.
  case notStored
  /// iOS started the app again long after the last fix.
  case askToContinue

  var title: String {
    switch self {
    case .mayHaveStopped: return "Recording may have stopped"
    case .waiting: return "Recording is waiting"
    case .appClosed, .storageFull, .notStored: return "Recording stopped"
    case .askToContinue: return "Continue recording?"
    }
  }

  var body: String {
    switch self {
    case .mayHaveStopped:
      return "Open the app to check your route."
    case .waiting(CaptureBlocker.locationServicesDisabled):
      return "Location Services are off. Turn them on to continue your route."
    case .waiting(CaptureBlocker.preciseLocationRequired):
      return "Precise Location is off. Turn it on in Settings to continue your route."
    case .waiting:
      return "The app may not use your location. Allow it in Settings to continue your route."
    case .appClosed:
      return "The app was closed. Open it to continue your route."
    case .storageFull:
      return "There is no storage space left. Free some space, then open the app to continue."
    case .notStored:
      return "Your route could not be saved. Open the app to continue."
    case .askToContinue:
      return "Your route has had no location for a long time. Open the app to continue or finish it."
    }
  }
}

/// The system calls ``RecordingNotifier`` makes, so tests can supply their own.
protocol NotificationClient: AnyObject {
  /// Shows `notice` in `delay` seconds and replaces the previous one.
  /// `completion` may run on any queue.
  func schedule(_ notice: RecordingNotice, after delay: TimeInterval, completion: @escaping () -> Void)
  /// Takes back a notice that has not appeared yet.
  func cancelPending()
  func removeDelivered()
  /// Never shows a dialog. Answers on any queue.
  func readAuthorization(_ completion: @escaping (UNAuthorizationStatus) -> Void)
  /// Shows iOS's question once; later calls answer at once, on any queue.
  func requestAuthorization(_ completion: @escaping () -> Void)
}

final class SystemNotificationClient: NotificationClient {
  // One identifier: there is never more than one notice about a recording.
  private static let identifier = "flutter_background_location.recording"

  // Read when needed: it does not exist in a process without an app bundle.
  private var center: UNUserNotificationCenter { .current() }

  func schedule(
    _ notice: RecordingNotice,
    after delay: TimeInterval,
    completion: @escaping () -> Void
  ) {
    let content = UNMutableNotificationContent()
    content.title = NSString.localizedUserNotificationString(forKey: notice.title, arguments: nil)
    content.body = NSString.localizedUserNotificationString(forKey: notice.body, arguments: nil)
    content.sound = .default
    let request = UNNotificationRequest(
      identifier: Self.identifier,
      content: content,
      trigger: UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
    )
    // An error means that the user refused notifications. Recording goes on.
    center.add(request) { _ in completion() }
  }

  func cancelPending() {
    center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
  }

  func removeDelivered() {
    center.removeDeliveredNotifications(withIdentifiers: [Self.identifier])
  }

  func readAuthorization(_ completion: @escaping (UNAuthorizationStatus) -> Void) {
    center.getNotificationSettings { completion($0.authorizationStatus) }
  }

  func requestAuthorization(_ completion: @escaping () -> Void) {
    center.requestAuthorization(options: [.alert, .sound]) { _, _ in completion() }
  }
}

/// Tells the user when a recording ends without them.
///
/// iOS ends or suspends an app without running any of its code. So a running
/// recording keeps a notice scheduled and pushes it back while it runs, with
/// its fixes and with a timer: once nothing runs any more, it appears. When
/// our code does run and knows better, the notice says so at once. It only
/// appears if the user allowed notifications, and nothing here asks for that.
/// Used on the main thread.
final class RecordingNotifier {
  /// How long nothing may run before the notice appears. At a stop iOS may
  /// suspend the app until the phone moves again.
  static let movingDelay: TimeInterval = 15 * 60
  static let stopDelay: TimeInterval = 60 * 60
  /// How often a running recording pushes the notice back.
  static let renewalInterval: TimeInterval = 5 * 60
  /// iOS shows no notice while the app is on screen, and an app that is being
  /// closed still is.
  static let immediateDelay: TimeInterval = 2
  /// A renewal this long after its time came late: timers are a few seconds
  /// late in a running app, minutes only in one that did not run.
  static let lateAfter: TimeInterval = 60

  /// What a renewal says about the time before it.
  enum Lateness {
    /// The notice's time had come, so it appeared, if the user allows
    /// notices, although the recording goes on. Pushing it back erased it.
    case noticeDue
    /// The renewal came after its time, before the notice's.
    case renewalLate
  }

  /// Told about every renewal that was not on time, for the support report.
  var onLate: ((Lateness) -> Void)?

  private let client: NotificationClient
  private let clock: () -> Date
  private var atStop = false
  private var renewedAt: Date?
  private var renewal: DispatchWorkItem?

  init(client: NotificationClient = SystemNotificationClient(), clock: @escaping () -> Date = Date.init) {
    self.client = client
    self.clock = clock
  }

  /// The recording runs. Cheap to call for every fix.
  func recordingRuns(atStop: Bool) {
    pushBack(atStop: atStop, isDue: false)
  }

  /// `isDue`: the renewal's own time has come, whatever the clock says.
  private func pushBack(atStop: Bool, isDue: Bool) {
    let now = clock()
    if !isDue, let renewedAt, self.atStop == atStop, renewedAt <= now,
      now.timeIntervalSince(renewedAt) < Self.renewalInterval
    {
      return
    }
    if let renewedAt, let lateness = lateness(after: now.timeIntervalSince(renewedAt)) {
      onLate?(lateness)
    }
    self.atStop = atStop
    renewedAt = now
    client.schedule(.mayHaveStopped, after: atStop ? Self.stopDelay : Self.movingDelay) {}
    // A notice that did appear is out of date.
    client.removeDelivered()
    scheduleRenewal()
  }

  /// Shows `notice` at once instead of the scheduled one. `handedOver` runs
  /// once iOS has it, on any queue.
  func show(_ notice: RecordingNotice, handedOver: @escaping () -> Void = {}) {
    stopRenewing()
    client.schedule(notice, after: Self.immediateDelay, completion: handedOver)
  }

  /// The user paused or ended the recording.
  func clear() {
    stopRenewing()
    client.cancelPending()
    client.removeDelivered()
  }

  /// What `age`, the time since the notice was last pushed back, says. Called
  /// before `atStop` changes: the notice's time is the one it was given then.
  private func lateness(after age: TimeInterval) -> Lateness? {
    if age >= (atStop ? Self.stopDelay : Self.movingDelay) { return .noticeDue }
    if age >= Self.renewalInterval + Self.lateAfter { return .renewalLate }
    return nil
  }

  /// The wall clock goes on while the app is suspended, so a suspension that
  /// ends pushes the notice back at once.
  private func scheduleRenewal() {
    renewal?.cancel()
    let item = DispatchWorkItem { [weak self] in
      guard let self, self.renewedAt != nil else { return }
      self.pushBack(atStop: self.atStop, isDue: true)
    }
    renewal = item
    DispatchQueue.main.asyncAfter(wallDeadline: .now() + Self.renewalInterval, execute: item)
  }

  private func stopRenewing() {
    renewal?.cancel()
    renewal = nil
    renewedAt = nil
  }
}
