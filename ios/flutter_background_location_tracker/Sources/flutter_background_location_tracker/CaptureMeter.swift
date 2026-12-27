import Foundation

/// How long the phone recorded and how much of it with the settings for stops,
/// day by day, for the support report. Times only; nothing says where the
/// phone was. Used on the main thread.
final class CaptureMeter {
  static let keptDays = 7
  private static let dayMs: Int64 = 24 * 60 * 60 * 1_000
  private static let storageKey = "flutter_background_location.recording_days"
  private static let keys = ["epochDay", "recordingMs", "stopProfileMs"]

  private let userDefaults: UserDefaults
  /// Milliseconds since boot, also while the phone sleeps.
  private let now: () -> Int64
  private let wallMs: () -> Int64
  private var days: [[String: Int64]]
  private var recording = false
  private var stopProfile = false
  private var countedUntil: Int64 = 0

  init(
    userDefaults: UserDefaults,
    now: @escaping () -> Int64 = {
      Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1_000_000)
    },
    wallMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) }
  ) {
    self.userDefaults = userDefaults
    self.now = now
    self.wallMs = wallMs
    days = Self.stored(in: userDefaults)
  }

  /// What holds from now on. The time since the last call counts as what held
  /// until now.
  func note(recording: Bool, stopProfile: Bool) {
    count()
    self.recording = recording
    self.stopProfile = recording && stopProfile
  }

  /// Counts up to now and keeps it across a restart of the app.
  func save() {
    count()
    userDefaults.set(
      days.map { $0.mapValues { NSNumber(value: $0) } }, forKey: Self.storageKey)
  }

  private func count() {
    let time = now()
    let passed = max(0, time - countedUntil)
    countedUntil = time
    guard recording, passed > 0 else { return }
    let today = Self.day(of: wallMs())
    // A clock that was set back goes on counting on the newest day.
    if (days.last?["epochDay"] ?? .min) < today {
      days.append(["epochDay": today, "recordingMs": 0, "stopProfileMs": 0])
      days = Array(days.suffix(Self.keptDays))
    }
    days[days.count - 1]["recordingMs", default: 0] += passed
    if stopProfile { days[days.count - 1]["stopProfileMs", default: 0] += passed }
  }

  private static func day(of wallMs: Int64) -> Int64 {
    Int64((Double(wallMs) / Double(dayMs)).rounded(.down))
  }

  /// The days counted so far, oldest first.
  static func stored(in userDefaults: UserDefaults) -> [[String: Int64]] {
    let days = userDefaults.array(forKey: storageKey) ?? []
    return days.compactMap { day in
      guard let values = day as? [String: NSNumber], Set(values.keys) == Set(keys) else {
        return nil
      }
      return values.mapValues(\.int64Value)
    }.suffix(keptDays)
  }
}
