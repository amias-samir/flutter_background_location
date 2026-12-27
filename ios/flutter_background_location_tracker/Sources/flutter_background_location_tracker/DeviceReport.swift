import UIKit

/// What a support report says about the phone (`getDeviceReport`): nothing
/// that identifies it or its owner, such as the name the owner gave it.
enum DeviceReport {
  static func map() -> [String: Any] {
    [
      "platform": "ios",
      "osVersion": UIDevice.current.systemVersion,
      "apiLevel": NSNull(),
      "manufacturer": "Apple",
      "model": model,
      // iOS doesn't tell an app why it ended.
      "lastExitReason": NSNull(),
      "lastExitAt": NSNull(),
    ]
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
