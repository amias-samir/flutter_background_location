import CoreLocation
import XCTest

@testable import flutter_background_location_tracker

/// A route that is to go on after iOS ended the app (`significantChange`).
final class RelaunchRecoveryTests: ServiceTestCase {
  private var generation: String? { state["captureGenerationId"] as? String }

  /// Records a fix and ends the process, `hours` ago.
  private func endProcess(hoursAgo hours: Double = 0) throws {
    try start()
    location.deliver(fix())
    settle()
    center.post(name: UIApplication.willTerminateNotification, object: nil)
    let ended = Date().addingTimeInterval(-hours * 3_600).timeIntervalSince1970
    for key in ["last_provider_callback_at", "native_session_started_at"] {
      defaults.set(ended, forKey: "flutter_background_location.\(key)")
    }
  }

  func testTheRouteGoesOnInANewGeneration() throws {
    try endProcess()
    let before = generation
    XCTAssertTrue(marker.exists)

    launch()
    XCTAssertEqual(state["lifecycle"] as? String, "starting")
    // The fix that made iOS start the app.
    location.deliver(fix())
    try initialize()

    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertEqual(state["recoveredFromTermination"] as? Bool, true)
    XCTAssertNotEqual(generation, before)
    XCTAssertTrue(location.isUpdating)
    XCTAssertTrue(location.isMonitoring)
    XCTAssertEqual(notifications.notices, [])
    XCTAssertEqual(
      try journaled().map { $0["captureOrigin"] as? String }, ["probeBurst", "relaunchBuffer"])
  }

  func testWhileUsingIsEnoughToGoOn() throws {
    try endProcess()
    launch { $0.authorization = .authorizedWhenInUse }
    try initialize()
    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertTrue(location.isUpdating)
  }

  func testARouteThatMayNotRecordWaits() throws {
    try endProcess()
    launch { $0.servicesEnabled = false }
    try initialize()

    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertEqual(state["captureBlocker"] as? String, "location_services_disabled")
    XCTAssertFalse(location.isUpdating)
    XCTAssertTrue(location.isMonitoring)
    XCTAssertEqual(notifications.notices, [.waiting("location_services_disabled")])
    let since = state["captureBlockedSince"] as? Int64

    // iOS may start the app many times; the user is told once.
    launch { $0.servicesEnabled = false }
    try initialize()
    XCTAssertEqual(notifications.notices, [])
    XCTAssertEqual(state["captureBlockedSince"] as? Int64, since)

    launch()
    try initialize()
    XCTAssertTrue(state["captureBlocker"] is NSNull)
    XCTAssertTrue(location.isUpdating)
    location.deliver(fix())
    XCTAssertEqual(
      try journaled().last?["captureBlockedBy"] as? String, "location_services_disabled")
  }

  func testAfterTwelveHoursTheUserIsAsked() throws {
    try endProcess(hoursAgo: 11)
    launch()
    try initialize()
    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    let _: Result<[String: Any], Error> = try answer {
      service.stop(reason: nil, completion: $0)
    }

    try endProcess(hoursAgo: 13)
    let stored = try journaled().count
    launch()
    location.deliver(fix())
    try initialize()

    XCTAssertEqual(state["lifecycle"] as? String, "interrupted")
    XCTAssertFalse(location.isUpdating)
    XCTAssertFalse(location.isMonitoring)
    XCTAssertFalse(marker.exists)
    XCTAssertEqual(notifications.notices, [.askToContinue])
    XCTAssertEqual(try journaled().count, stored)

    // The user continues.
    let resumed: Result<[String: Any], Error> = try answer {
      service.resume(trackId: nil, configuration: nil, completion: $0)
    }
    XCTAssertEqual(try resumed.get()["lifecycle"] as? String, "tracking")
    XCTAssertEqual(notifications.pending, .mayHaveStopped)
  }

  func testTheOtherModeStillInterruptsTheRoute() throws {
    try start("route-1", .interrupted)
    XCTAssertFalse(marker.exists)
    XCTAssertFalse(location.isMonitoring)
    launch()
    try initialize()
    XCTAssertEqual(state["lifecycle"] as? String, "interrupted")
    XCTAssertFalse(location.isUpdating)
  }

  /// Before the first unlock nothing about the route can be read, not even
  /// that there is one. Only the marker says so.
  func testBeforeTheFirstUnlockTheAppStaysInReach() throws {
    try start()
    let saved = defaults.dictionaryRepresentation()
      .filter { $0.key.hasPrefix("flutter_background_location.") }
    XCTAssertTrue(marker.exists)
    for key in saved.keys { defaults.removeObject(forKey: key) }

    var unlocked = false
    launch(unlocked: { unlocked })
    try initialize()
    XCTAssertEqual(state["lifecycle"] as? String, "idle")
    XCTAssertTrue(location.isMonitoring)
    location.deliver(fix())
    XCTAssertTrue(marker.exists)

    for (key, value) in saved { defaults.set(value, forKey: key) }
    unlocked = true
    center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    settle()

    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertTrue(location.isUpdating)
    XCTAssertEqual(
      try journaled().map { $0["captureOrigin"] as? String }, ["relaunchBuffer"])
  }

  func testAMarkerWithoutARouteStopsTheMonitoringAgain() throws {
    marker.set(true)
    var unlocked = false
    launch(unlocked: { unlocked })
    try initialize()
    XCTAssertTrue(location.isMonitoring)

    unlocked = true
    center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    settle()

    XCTAssertEqual(state["lifecycle"] as? String, "idle")
    XCTAssertFalse(location.isMonitoring)
  }

  /// Some iOS versions answer with empty settings in an app that was started
  /// before the first unlock, also afterwards.
  func testSettingsThatStayEmptyAreReported() throws {
    try start()
    let saved = defaults.dictionaryRepresentation()
      .filter { $0.key.hasPrefix("flutter_background_location.") }
    for key in saved.keys { defaults.removeObject(forKey: key) }
    var unlocked = false
    launch(unlocked: { unlocked })
    try initialize()
    XCTAssertEqual(notifications.notices, [])

    unlocked = true
    center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
    settle()

    XCTAssertEqual(notifications.notices, [.askToContinue])
    XCTAssertFalse(marker.exists)

    // The user opens the app, and the route goes on.
    for (key, value) in saved { defaults.set(value, forKey: key) }
    launch()
    try initialize()
    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertTrue(marker.exists)
  }

  /// The user ended the recording, whether the last steps are in or not.
  func testAnAppThatEndsDuringAPauseOrStopDoesNotRecordAgain() throws {
    for ending in ["pause", "stop"] {
      launch()
      try start("route-\(ending)")
      steps.deliver(10, through: Date())
      settle()
      steps.answersQueries = false
      if ending == "pause" {
        service.pause { _ in }
      } else {
        service.stop(reason: nil) { _ in }
      }
      XCTAssertFalse(marker.exists, ending)
      XCTAssertFalse(location.isMonitoring, ending)

      launch()
      try initialize()
      XCTAssertEqual(state["lifecycle"] as? String, "interrupted", ending)
      XCTAssertFalse(location.isUpdating, ending)
      let _: Result<[String: Any], Error> = try answer {
        service.stop(reason: nil, completion: $0)
      }
    }
  }

  func testAClosedAppIsReported() throws {
    try start()
    center.post(name: UIApplication.willTerminateNotification, object: nil)
    XCTAssertEqual(notifications.pending, .appClosed)

    let _: Result<[String: Any], Error> = try answer(service.pause(completion:))
    center.post(name: UIApplication.willTerminateNotification, object: nil)
    XCTAssertNil(notifications.pending)
  }

  // MARK: - The way in

  func testTheMarkerIsAFileOfItsOwn() {
    let marker = RecordingMarker(baseDirectory: directory)
    XCTAssertFalse(marker.exists)
    marker.set(false)
    marker.set(true)
    marker.set(true)
    XCTAssertTrue(RecordingMarker(baseDirectory: directory).exists)
    marker.set(false)
    XCTAssertFalse(marker.exists)
  }

  /// The Objective-C class was loaded with the app, and finds the Swift one by
  /// its name. A renamed class or method would only show on a relaunch.
  func testTheLaunchObserverStartsTheServiceForARecordingRoute() throws {
    XCTAssertTrue(LaunchRecovery.isObserving)
    XCTAssertEqual(service.capabilitiesMap()["launchObserverActive"] as? Bool, true)

    let observer = try XCTUnwrap(NSClassFromString("FBLLaunchObserver") as? NSObject.Type)
    let shared = BackgroundLocationService.shared
    let listener = StatusObserver()
    shared.addObserver(listener)
    defer {
      shared.removeObserver(listener)
      RecordingMarker().set(false)
    }
    func finishLaunching() {
      observer.perform(NSSelectorFromString("applicationDidFinishLaunching"))
      let done = expectation(description: "journal opened")
      shared.nativeJournalDiagnostic(performMaintenance: false) { _ in done.fulfill() }
      wait(for: [done], timeout: 10)
    }

    RecordingMarker().set(false)
    finishLaunching()
    XCTAssertEqual(listener.statuses.count, 0)

    RecordingMarker().set(true)
    finishLaunching()
    XCTAssertGreaterThan(listener.statuses.count, 0)
  }
}
