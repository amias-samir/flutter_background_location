import Foundation

/// How long the phone recorded and how much of it with the settings for stops,
/// day by day, for the support report, and how often the notice that a
/// recording may have stopped was due or pushed back late while it ran on.
/// Times and counts only; nothing says where the phone was. Used on the main
/// thread.
final class CaptureMeter {
  static let keptDays = 7
  private static let dayMs: Int64 = 24 * 60 * 60 * 1_000
  private static let storageKey = "flutter_background_location.recording_days"
  /// What every stored day has. The counts after them came later, so a day
  /// from an earlier version lacks them.
  private static let oldestKeys = ["epochDay", "recordingMs", "stopProfileMs"]
  private static let keys = oldestKeys + ["noticesDue", "lateRenewals"]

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

  /// The notice "Recording may have stopped" was pushed back after its time
  /// (`due`: it had appeared, if the user allows notices), or later than a
  /// running app does it. Both say that the app did not run for a while.
  func noticePushedBack(due: Bool) {
    count()
    days[today()][due ? "noticesDue" : "lateRenewals", default: 0] += 1
  }

  /// Forgets every day, because somebody erased everything they had on this
  /// phone and the days say when they recorded.
  func clear() {
    count()
    days = []
    userDefaults.removeObject(forKey: Self.storageKey)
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
    let today = today()
    days[today]["recordingMs", default: 0] += passed
    if stopProfile { days[today]["stopProfileMs", default: 0] += passed }
  }

  /// Where today is in `days`, added when it is not there yet.
  private func today() -> Int {
    let today = Self.day(of: wallMs())
    // A clock that was set back goes on counting on the newest day.
    if (days.last?["epochDay"] ?? .min) < today {
      var day = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, Int64(0)) })
      day["epochDay"] = today
      days.append(day)
      days = Array(days.suffix(Self.keptDays))
    }
    return days.count - 1
  }

  private static func day(of wallMs: Int64) -> Int64 {
    Int64((Double(wallMs) / Double(dayMs)).rounded(.down))
  }

  /// The days counted so far, oldest first.
  static func stored(in userDefaults: UserDefaults) -> [[String: Int64]] {
    let days = userDefaults.array(forKey: storageKey) ?? []
    return days.compactMap { day in
      guard let values = day as? [String: NSNumber],
        Set(values.keys).isSuperset(of: oldestKeys), Set(values.keys).isSubset(of: keys)
      else {
        return nil
      }
      // What an earlier version did not count yet reads as 0.
      return Dictionary(uniqueKeysWithValues: keys.map { ($0, values[$0]?.int64Value ?? 0) })
    }.suffix(keptDays)
  }
}
