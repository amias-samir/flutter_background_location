import Foundation

/// What one `requestPermissions` call asks for.
struct PermissionRequest {
  /// One question iOS can ask.
  enum Step {
    case whileUsing
    case always
    case motion
    case notifications
  }

  let location: Bool
  let background: Bool
  let motion: Bool
  let notifications: Bool

  /// The setup asks for one permission per call and says so for each of them.
  /// A call that doesn't mention `location` is an older one: it means location
  /// and motion, and never asks for notifications.
  init(arguments: [String: Any]) {
    func isSet(_ key: String) -> Bool? { arguments[key] as? Bool }
    if let location = isSet("location") {
      self.location = location
      background = isSet("backgroundLocation") ?? isSet("background") ?? false
      motion = isSet("activityRecognition") ?? isSet("motion") ?? false
      notifications = isSet("notifications") ?? false
    } else {
      location = true
      background = isSet("background") ?? true
      motion = isSet("motion") ?? true
      notifications = false
    }
  }
}
