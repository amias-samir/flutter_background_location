import CoreLocation
import XCTest

@testable import flutter_background_location_tracker

/// A running route that loses access to the location waits and goes on by
/// itself.
final class WaitingRouteTests: ServiceTestCase {
  private var generation: String? { state["captureGenerationId"] as? String }
  private var blocker: String? { state["captureBlocker"] as? String }

  func testARouteWaitsWhileLocationServicesAreOffAndGoesOnByItself() throws {
    try start()
    XCTAssertTrue(state["captureBlocker"] is NSNull)
    XCTAssertTrue(state["captureBlockedSince"] is NSNull)
    location.deliver(fix())
    settle()
    let first = generation
    let statusesBefore = statuses.count

    location.change { $0.servicesEnabled = false }

    XCTAssertEqual(blocker, "location_services_disabled")
    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertEqual(state["isTracking"] as? Bool, true)
    XCTAssertEqual(state["motionState"] as? String, "unknown")
    XCTAssertEqual(state["locationServicesEnabled"] as? Bool, false)
    let since = try XCTUnwrap(state["captureBlockedSince"] as? Int64)
    XCTAssertEqual(Double(since) / 1_000, Date().timeIntervalSince1970, accuracy: 5)
    XCTAssertFalse(location.isUpdating)
    XCTAssertTrue(location.isMonitoring)
    XCTAssertEqual(generation, first)
    XCTAssertEqual(notifications.pending, .waiting("location_services_disabled"))

    // The same change reported again tells the user nothing new.
    location.change { _ in }
    XCTAssertEqual(notifications.notices.count, 1)

    location.change { $0.servicesEnabled = true }

    XCTAssertNil(blocker)
    XCTAssertTrue(state["captureBlockedSince"] is NSNull)
    XCTAssertTrue(location.isUpdating)
    XCTAssertNotEqual(generation, first)
    XCTAssertEqual(notifications.pending, .mayHaveStopped)
    // The route never stopped recording as far as anyone could tell.
    XCTAssertEqual(
      Set(statuses[statusesBefore...].compactMap { $0["lifecycle"] as? String }), ["tracking"])

    location.deliver(fix(), fix())
    let stored = try journaled()
    XCTAssertEqual(
      stored.map { $0["captureBlockedBy"] as? String },
      [nil, "location_services_disabled", nil])
    settle()
    XCTAssertEqual(
      events.map { $0["captureBlockedBy"] as? String },
      [nil, "location_services_disabled", nil])
  }

  func testEachMissingAccessHasItsCode() throws {
    let cases: [((FakeLocationProvider) -> Void, String)] = [
      ({ $0.servicesEnabled = false }, "location_services_disabled"),
      ({ $0.authorization = .denied }, "foreground_location_required"),
      ({ $0.authorization = .restricted }, "foreground_location_required"),
      ({ $0.authorization = .notDetermined }, "foreground_location_required"),
      ({ $0.isPrecise = false }, "precise_location_required"),
    ]
    for (lose, code) in cases {
      launch()
      try start()
      location.change(lose)
      XCTAssertEqual(blocker, code)
      XCTAssertEqual(state["lifecycle"] as? String, "tracking")
      let _: Result<[String: Any], Error> = try answer {
        service.stop(reason: nil, completion: $0)
      }
    }
  }

  func testWhileUsingIsEnoughForARunningRoute() throws {
    try start()
    let first = generation

    location.change { $0.authorization = .authorizedWhenInUse }

    XCTAssertNil(blocker)
    XCTAssertTrue(location.isUpdating)
    XCTAssertEqual(generation, first)
    XCTAssertEqual(notifications.notices, [])
  }

  func testAnotherMissingAccessKeepsTheTimeTheWaitBegan() throws {
    try start()
    location.change { $0.servicesEnabled = false }
    let since = state["captureBlockedSince"] as? Int64
    let first = generation

    location.change {
      $0.servicesEnabled = true
      $0.isPrecise = false
    }

    XCTAssertEqual(blocker, "precise_location_required")
    XCTAssertEqual(state["captureBlockedSince"] as? Int64, since)
    XCTAssertEqual(generation, first)
    XCTAssertEqual(
      notifications.notices,
      [.waiting("location_services_disabled"), .waiting("precise_location_required")])
  }

  func testADenialFromCoreLocationMakesTheRouteWait() throws {
    try start()
    location.authorization = .denied
    location.delegate?.locationManager?(CLLocationManager(), didFailWithError: CLError(.denied))
    XCTAssertEqual(blocker, "foreground_location_required")
    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
  }

  func testComingBackToTheAppChecksTheAccessAgain() throws {
    try start()
    location.change { $0.authorization = .denied }
    // Nobody reports this one.
    location.authorization = .authorizedAlways
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    XCTAssertNil(blocker)
    XCTAssertTrue(location.isUpdating)
  }

  func testCommandsWorkWhileTheRouteWaits() throws {
    try start()
    location.change { $0.servicesEnabled = false }

    let paused: Result<[String: Any], Error> = try answer(service.pause(completion:))
    let pausedState = try paused.get()
    XCTAssertEqual(pausedState["lifecycle"] as? String, "paused")
    XCTAssertTrue(pausedState["captureBlocker"] is NSNull)
    XCTAssertFalse(location.isMonitoring)
    XCTAssertNil(notifications.pending)

    let refused: Result<[String: Any], Error> = try answer {
      service.resume(trackId: nil, configuration: nil, completion: $0)
    }
    XCTAssertThrowsError(try refused.get()) {
      XCTAssertEqual(
        ($0 as? BackgroundLocationServiceError)?.code, "location_services_disabled")
    }

    // The first fix after the pause still explains the gap before it.
    location.change { $0.servicesEnabled = true }
    XCTAssertEqual(state["lifecycle"] as? String, "paused")
    let resumed: Result<[String: Any], Error> = try answer {
      service.resume(trackId: nil, configuration: nil, completion: $0)
    }
    _ = try resumed.get()
    location.deliver(fix())
    XCTAssertEqual(
      try journaled().map { $0["captureBlockedBy"] as? String }, ["location_services_disabled"])

    location.change { $0.servicesEnabled = false }
    let stopped: Result<[String: Any], Error> = try answer {
      service.stop(reason: "completed", completion: $0)
    }
    XCTAssertEqual(try stopped.get()["lifecycle"] as? String, "idle")
    XCTAssertFalse(marker.exists)

    // Another route has nothing to do with it.
    location.change { $0.servicesEnabled = true }
    try start("route-2")
    location.deliver(fix())
    XCTAssertNil(try journaled().last?["captureBlockedBy"])
  }

  func testAConfigurationThatArrivesWhileWaitingAppliesAfterwards() throws {
    try start("route-1", .interrupted)
    XCTAssertFalse(location.isMonitoring)
    location.change { $0.servicesEnabled = false }

    let state = service.update(configuration: configuration(.significantChange))

    XCTAssertEqual(state["captureBlocker"] as? String, "location_services_disabled")
    XCTAssertFalse(location.isUpdating)
    XCTAssertTrue(location.isMonitoring)
    XCTAssertTrue(marker.exists)
    location.change { $0.servicesEnabled = true }
    XCTAssertTrue(location.isUpdating)
    XCTAssertTrue(location.showsBackgroundLocationIndicator)
  }

  /// Nothing is stopped for it, because in the background iOS may refuse to
  /// start it again.
  func testNewSettingsApplyToARunningRecording() throws {
    try start("route-1", .interrupted)
    let before = state
    XCTAssertEqual(location.starts, 1)
    func motionStarts() -> Int {
      statuses.filter { ($0["message"] as? String)?.hasPrefix("motion_") == true }.count
    }
    let asked = motionStarts()

    let changed = TrackingConfiguration(dictionary: [
      "iosTerminationRecoveryMode": IOSTerminationRecoveryMode.significantChange.rawValue,
      "motionPolicyVersion": 2,
      "requireAlwaysAuthorization": false,
      "desiredAccuracy": "nearestTenMeters",
      "movingDistanceFilterMeters": 40.0,
    ])
    let state = service.update(configuration: changed)

    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertEqual(state["captureGenerationId"] as? String, before["captureGenerationId"] as? String)
    XCTAssertEqual(location.starts, 1)
    XCTAssertTrue(location.isUpdating)
    XCTAssertTrue(location.isMonitoring)
    XCTAssertTrue(marker.exists)
    XCTAssertEqual(location.distanceFilter, changed.movingDistanceFilterMeters)
    XCTAssertEqual(location.desiredAccuracy, changed.movingDesiredAccuracy)
    // Core Motion is asked what the person does now. (A simulator cannot say.)
    XCTAssertEqual(motionStarts(), asked + 1)

    location.deliver(fix())
    XCTAssertEqual(try journaled().count, 1)

    // The app that iOS starts again records with them.
    launch()
    try initialize()
    XCTAssertEqual(self.state["lifecycle"] as? String, "tracking")
    XCTAssertTrue(location.isMonitoring)
  }

  /// iOS may suspend an app that also monitors significant changes unless its
  /// indicator is on.
  func testTheIndicatorIsOnInRelaunchMode() throws {
    for (mode, shows) in [
      (IOSTerminationRecoveryMode.significantChange, true), (.interrupted, false),
    ] {
      launch()
      let configuration = TrackingConfiguration(dictionary: [
        "iosTerminationRecoveryMode": mode.rawValue,
        "requireAlwaysAuthorization": false,
        "showBackgroundLocationIndicator": false,
      ])
      let _: Result<[String: Any], Error> = try answer {
        service.start(trackId: "route-1", configuration: configuration, completion: $0)
      }
      XCTAssertEqual(location.showsBackgroundLocationIndicator, shows)
      let _: Result<[String: Any], Error> = try answer {
        service.stop(reason: nil, completion: $0)
      }
    }
  }
}

/// What the service does with fixes and with a journal that fails.
final class CaptureErrorTests: ServiceTestCase {
  func testAFixWithoutAPositionIsNotAFix() throws {
    try start()
    location.deliver(
      fix(accuracy: -1),
      CLLocation(
        coordinate: CLLocationCoordinate2D(latitude: .nan, longitude: 0), altitude: 0,
        horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date()),
      fix())
    XCTAssertEqual(try journaled().count, 1)
  }

  func testAnInvalidNumberNeverCostsTheFix() throws {
    try start()
    location.deliver(fix(altitude: .nan))
    let stored = try XCTUnwrap(journaled().first)
    XCTAssertTrue(stored["altitude"] is NSNull)
    settle()
    XCTAssertTrue(events.first?["altitude"] is NSNull)
    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
  }

  func testAFailedReadLeavesTheRecordingAlone() throws {
    try start()
    let other = try TestDatabase(journalFile)
    try other.run("BEGIN EXCLUSIVE")

    let read: Result<[[String: Any]], Error> = try answer(service.pendingLocations(completion:))
    XCTAssertThrowsError(try read.get()) {
      XCTAssertEqual(($0 as? BackgroundLocationServiceError)?.code, "location_journal_failure")
    }

    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertTrue(location.isUpdating)
    XCTAssertEqual(notifications.notices, [])
    try other.run("COMMIT")
    location.deliver(fix())
    XCTAssertEqual(try journaled().count, 1)
  }

  func testFixesThatCannotBeStoredEndTheRecordingVisibly() throws {
    try start()
    let other = try TestDatabase(journalFile)
    try other.run("BEGIN EXCLUSIVE")
    location.deliver(fix())
    let failed = expectation(
      for: NSPredicate { _, _ in self.state["lifecycle"] as? String == "failed" },
      evaluatedWith: nil)
    wait(for: [failed], timeout: 10)

    XCTAssertFalse(location.isUpdating)
    XCTAssertFalse(location.isMonitoring)
    XCTAssertFalse(marker.exists)
    XCTAssertEqual(notifications.pending, .notStored)
    XCTAssertEqual(state["locationJournalHealthy"] as? Bool, false)
  }

  func testAStartThatCannotOpenTheJournalChangesNothing() throws {
    try start()
    let _: Result<[String: Any], Error> = try answer(service.pause(completion:))
    let other = try TestDatabase(journalFile)
    launch()
    try other.run("BEGIN EXCLUSIVE")

    let resumed: Result<[String: Any], Error> = try answer {
      service.resume(trackId: nil, configuration: nil, completion: $0)
    }

    XCTAssertThrowsError(try resumed.get())
    XCTAssertEqual(state["lifecycle"] as? String, "paused")
  }

  func testAFullDiskHasItsOwnCode() {
    let error = BackgroundLocationServiceError(
      journalError: NativeLocationJournalError.storageFull)
    XCTAssertEqual(error.code, "location_journal_storage_full")
    XCTAssertEqual(
      BackgroundLocationServiceError(
        journalError: NativeLocationJournalError.capacity(current: 1, maximum: 1)
      ).code, "location_journal_capacity")
    XCTAssertEqual(
      BackgroundLocationServiceError(journalError: NativeLocationJournalError.invalidCursor).code,
      "native_journal_cursor_invalid")
  }
}

/// The final step count of a generation names its route and stays until a
/// newer generation ends.
final class FinalStepCountTests: ServiceTestCase {
  private var final: [String: Any]? { state["stepFinal"] as? [String: Any] }

  private func walk(_ count: Int) {
    steps.deliver(count, through: Date())
    settle()
  }

  func testTheFinalCountOutlivesTheStartOfTheNextRoute() throws {
    try start("route-1")
    walk(40)
    steps.queryAnswer = StepCountReading(steps: 42, endDate: Date())
    let _: Result<[String: Any], Error> = try answer {
      service.stop(reason: nil, completion: $0)
    }
    XCTAssertEqual(final?["stepCount"] as? Int, 42)
    XCTAssertEqual(final?["trackId"] as? String, "route-1")

    try start("route-2")
    walk(3)
    XCTAssertEqual(final?["trackId"] as? String, "route-1")

    steps.queryAnswer = StepCountReading(steps: 5, endDate: Date())
    let _: Result<[String: Any], Error> = try answer(service.pause(completion:))
    XCTAssertEqual(final?["stepCount"] as? Int, 5)
    XCTAssertEqual(final?["trackId"] as? String, "route-2")

    // The next process still sends it.
    launch()
    XCTAssertEqual(final?["trackId"] as? String, "route-2")
  }

  func testALateAnswerCountsWhileTheNextGenerationRuns() throws {
    try start("route-1")
    let first = state["captureGenerationId"] as? String
    walk(40)
    steps.answersQueries = false
    location.change { $0.servicesEnabled = false }
    XCTAssertEqual(final?["stepCount"] as? Int, 40)
    location.change { $0.servicesEnabled = true }
    XCTAssertNotEqual(state["captureGenerationId"] as? String, first)

    steps.openQueries.last?(StepCountReading(steps: 47, endDate: Date()))
    settle()

    XCTAssertEqual(final?["stepCount"] as? Int, 47)
    XCTAssertEqual(final?["captureGenerationId"] as? String, first)
    XCTAssertEqual(final?["trackId"] as? String, "route-1")
  }

  func testAnAnswerForAnOlderGenerationIsIgnored() throws {
    try start("route-1")
    walk(40)
    steps.answersQueries = false
    location.change { $0.servicesEnabled = false }
    let older = steps.openQueries.last
    location.change { $0.servicesEnabled = true }
    walk(6)
    location.change { $0.servicesEnabled = false }
    let second = final?["captureGenerationId"] as? String
    XCTAssertEqual(final?["stepCount"] as? Int, 6)

    older?(StepCountReading(steps: 47, endDate: Date()))
    settle()

    XCTAssertEqual(final?["stepCount"] as? Int, 6)
    XCTAssertEqual(final?["captureGenerationId"] as? String, second)
  }

  func testErasingTheRouteErasesItsCount() throws {
    try start("route-1")
    walk(40)
    let _: Result<[String: Any], Error> = try answer {
      service.stop(reason: nil, completion: $0)
    }
    let _: Result<Int, Error> = try answer {
      service.deletePendingLocations(trackId: "route-2", completion: $0)
    }
    XCTAssertNotNil(final)
    let _: Result<Int, Error> = try answer {
      service.deletePendingLocations(trackId: "route-1", completion: $0)
    }
    XCTAssertNil(final)
    launch()
    XCTAssertNil(final)
  }
}
