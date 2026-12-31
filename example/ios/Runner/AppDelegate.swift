import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "tracking_example/share",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    )
    channel.setMethodCallHandler { call, result in
      guard call.method == "share", let paths = call.arguments as? [String] else {
        return result(FlutterMethodNotImplemented)
      }
      Self.share(paths.map { URL(fileURLWithPath: $0) }, result: result)
    }
  }

  /// Shows the system's share sheet for exported files.
  private static func share(_ files: [URL], result: FlutterResult) {
    let window = UIApplication.shared.connectedScenes
      .compactMap { ($0 as? UIWindowScene)?.windows.first(where: \.isKeyWindow) }
      .first
    guard var presenter = window?.rootViewController else {
      return result(
        FlutterError(code: "no_screen", message: "The app shows no screen.", details: nil))
    }
    while let presented = presenter.presentedViewController {
      presenter = presented
    }
    let sheet = UIActivityViewController(activityItems: files, applicationActivities: nil)
    // An iPad shows the sheet as a popover, which needs a place to point at.
    if let popover = sheet.popoverPresentationController {
      popover.sourceView = presenter.view
      popover.sourceRect = CGRect(
        x: presenter.view.bounds.midX, y: presenter.view.bounds.maxY, width: 0, height: 0)
      popover.permittedArrowDirections = []
    }
    presenter.present(sheet, animated: true)
    result(nil)
  }
}
