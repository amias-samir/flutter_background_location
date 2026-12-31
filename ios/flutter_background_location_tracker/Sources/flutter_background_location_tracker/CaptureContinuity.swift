import Foundation

/// Rules about when a fix was captured, kept apart from Core Location.
enum FixCaptureTime {
  /// Larger differences are not rounding or delivery delay.
  static let tolerance: TimeInterval = 2

  /// Whether a fix is a cached one from before the capture began. Core
  /// Location delivers the last known location first, which may be the road
  /// the host drove on minutes before tapping Start.
  ///
  /// After the clock was set back a new fix is earlier than the start too, but
  /// not old.
  static func predatesCapture(fixAt: Date, captureStartedAt: Date?, now: Date) -> Bool {
    guard let captureStartedAt else { return false }
    return captureStartedAt.timeIntervalSince(fixAt) > tolerance
      && now.timeIntervalSince(fixAt) > tolerance
  }

  /// Whether the phone's clock was set back since the fix at `previousFixAt`:
  /// that fix now lies in the future.
  static func clockMovedBack(previousFixAt: Date, now: Date) -> Bool {
    previousFixAt.timeIntervalSince(now) > tolerance
  }
}

/// Pure capture-generation state kept separate from Core Location so profile
/// changes cannot accidentally rotate the native continuity identity.
struct IOSCaptureGenerationState {
  private(set) var id: String?
  private(set) var startedAt: Date?

  mutating func rotate(id newID: String = UUID().uuidString, at date: Date = Date()) {
    id = newID
    startedAt = date
  }

  mutating func restore(id restoredID: String?, startedAt restoredDate: Date?) {
    id = restoredID
    startedAt = restoredDate
  }

  mutating func clear() {
    id = nil
    startedAt = nil
  }
}
