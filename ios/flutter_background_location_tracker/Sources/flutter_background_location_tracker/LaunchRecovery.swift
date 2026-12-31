import Foundation

#if canImport(flutter_background_location_tracker_launch)
  // Swift Package Manager builds the Objective-C class as its own module;
  // CocoaPods builds it into this one.
  import flutter_background_location_tracker_launch
#endif

/// An empty file that exists while a route records that is to go on after a
/// relaunch. Everything else about a route is unreadable until the phone is
/// unlocked for the first time after it was switched on; whether a file exists
/// is not.
struct RecordingMarker {
  private let file: URL?

  /// `baseDirectory` replaces Application Support, for tests.
  init(baseDirectory: URL? = nil) {
    let base =
      baseDirectory
      ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    // In the journal's folder, which no backup contains: a restored phone
    // records nothing.
    file = base?.appendingPathComponent("flutter_background_location/recording")
  }

  var exists: Bool {
    file.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
  }

  /// Best effort: without the marker the route goes on when the app is opened.
  func set(_ recording: Bool) {
    guard let file, recording != exists else { return }
    guard recording else {
      try? FileManager.default.removeItem(at: file)
      return
    }
    try? FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Data().write(to: file, options: .noFileProtection)
  }
}

/// What ``FBLLaunchObserver`` calls once the app has launched.
@objc(FBLLaunchRecovery)
final class LaunchRecovery: NSObject {
  /// Whether routes go on after a relaunch without a line in the host app.
  static var isObserving: Bool { FBLLaunchObserver.isObserving }

  @objc static func applicationDidFinishLaunching() {
    guard RecordingMarker().exists else { return }
    FlutterBackgroundLocationPlugin.prepareTerminationRecovery()
  }
}
