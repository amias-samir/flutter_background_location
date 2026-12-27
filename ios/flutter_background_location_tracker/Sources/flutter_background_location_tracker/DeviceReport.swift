import UIKit

/// What a support report says about the phone (`getDeviceReport`): nothing
/// that identifies it or its owner, such as the name the owner gave it.
enum DeviceReport {
  static func map(userDefaults: UserDefaults = .standard) -> [String: Any] {
    [
      "platform": "ios",
      "osVersion": UIDevice.current.systemVersion,
      "apiLevel": NSNull(),
      "manufacturer": "Apple",
      "model": model,
      // iOS doesn't tell an app why it ended.
      "lastExitReason": NSNull(),
      "lastExitAt": NSNull(),
      "recordingDays": CaptureMeter.stored(in: userDefaults),
    ]
  }

  /// Bytes the app can still store, nil when iOS does not say. It must stay on
  /// the phone (required-reason API, E174.1).
  static func freeStorage() -> Int64? {
    let home = URL(fileURLWithPath: NSHomeDirectory())
    let key = URLResourceKey.volumeAvailableCapacityForImportantUsageKey
    return (try? home.resourceValues(forKeys: [key]))?.volumeAvailableCapacityForImportantUsage
  }

  /// The model's code, such as "iPhone17,3".
  private static var model: String {
    if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
      return simulated
    }
    var system = utsname()
    uname(&system)
    return withUnsafeBytes(of: &system.machine) { bytes in
      String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
  }
}
