import CoreLocation
import XCTest

@testable import flutter_background_location_tracker

/// Replays the sampling-policy-3 fixture shared with Kotlin.
final class StopSamplingPolicyTests: XCTestCase {
  private let start = 1_792_000_000_000.0
  private let metersPerDegree = 111_195.07973436875

  private func fixture() throws -> [String: Any] {
    let url = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "stop_sampling_v1", withExtension: "json"))
    return try XCTUnwrap(
      try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
  }

  private func motion(_ config: [String: Any]) throws -> StationaryPolicyV2 {
    StationaryPolicyV2(
      stationaryConfidenceThreshold: try XCTUnwrap(config["stationaryConfidenceThreshold"] as? Int),
      movingConfidenceThreshold: try XCTUnwrap(config["movingConfidenceThreshold"] as? Int),
      movingConfirmationCount: try XCTUnwrap(config["movingConfirmationCount"] as? Int),
      confirmationMs: try XCTUnwrap(config["confirmationSeconds"] as? Double) * 1_000,
      maximumAcceptedAccuracyMeters: try XCTUnwrap(
        config["maximumAcceptedAccuracyMeters"] as? Double)
    )
  }

  private func reading(_ step: [String: Any], atMs: Double) throws -> StationaryPolicyV2.Reading? {
    guard let reading = step["reading"] as? [String: Any] else { return nil }
    return .init(
      type: try XCTUnwrap(reading["type"] as? String),
      confidence: try XCTUnwrap(reading["confidence"] as? Int),
      recordedAtMs: atMs,
      source: try XCTUnwrap(reading["source"] as? String)
    )
  }

  private func fix(_ step: [String: Any], origin: [String: Any], atMs: Double) throws
    -> StationaryPolicyV2.Fix?
  {
    guard let fix = step["fix"] as? [String: Any] else { return nil }
    let latitude = try XCTUnwrap(origin["latitude"] as? Double)
    let longitude = try XCTUnwrap(origin["longitude"] as? Double)
    let east = try XCTUnwrap(fix["east"] as? Double)
    let north = try XCTUnwrap(fix["north"] as? Double)
    return .init(
      latitude: latitude + north / metersPerDegree,
      longitude: longitude + east / (metersPerDegree * cos(latitude * .pi / 180)),
      accuracyMeters: fix["accuracy"] as? Double,
      speed: fix["speed"] as? Double,
      speedAccuracy: fix["speedAccuracy"] as? Double,
      hasVerticalAccuracy: fix["vertical"] as? Bool ?? false,
      mocked: false,
      observedAtMs: atMs
    )
  }

  func testReplaysEveryScenario() throws {
    let fixture = try fixture()
    let config = try XCTUnwrap(fixture["config"] as? [String: Any])
    let origin = try XCTUnwrap(fixture["origin"] as? [String: Any])
    let scenarios = try XCTUnwrap(fixture["scenarios"] as? [[String: Any]])
    XCTAssertEqual(scenarios.count, 21)
    for scenario in scenarios {
      let name = try XCTUnwrap(scenario["name"] as? String)
      var policy = StopSamplingPolicy(motion: try motion(config), adaptsStops: true)
      policy.countsSteps = try XCTUnwrap(scenario["countsSteps"] as? Bool)
      // Before sampling policy 3 motion policy 2 decided alone.
      var old = StopSamplingPolicy(motion: try motion(config), adaptsStops: false)
      var alone = try motion(config)
      for step in try XCTUnwrap(scenario["steps"] as? [[String: Any]]) {
        let seconds = try XCTUnwrap(step["t"] as? Double)
        let atMs = start + seconds * 1_000
        let place = "\(name) at t=\(Int(seconds))"
        let rate: StopSamplingPolicy.Rate
        let oldRate: StopSamplingPolicy.Rate
        if let reading = try reading(step, atMs: atMs) {
          rate = policy.onReading(reading, nowMs: atMs)
          oldRate = old.onReading(reading, nowMs: atMs)
          _ = alone.onReading(reading, nowMs: atMs)
        } else if let fix = try fix(step, origin: origin, atMs: atMs) {
          rate = policy.onFix(fix, nowMs: atMs)
          oldRate = old.onFix(fix, nowMs: atMs)
          _ = alone.onFix(fix)
        } else if let steps = step["steps"] as? Int {
          rate = policy.onSteps(steps, nowMs: atMs)
          oldRate = old.onSteps(steps, nowMs: atMs)
        } else if step["unavailable"] != nil {
          rate = policy.onActivityUnavailable(nowMs: atMs)
          oldRate = old.onActivityUnavailable(nowMs: atMs)
          _ = alone.onActivityUnavailable(nowMs: atMs)
        } else {
          rate = policy.evaluate(nowMs: atMs)
          oldRate = old.evaluate(nowMs: atMs)
          _ = alone.evaluate(nowMs: atMs)
        }
        XCTAssertEqual(oldRate, alone.profile == .stationary ? .stop : .moving, place)
        guard let expected = step["expect"] as? [String: Any] else { continue }
        XCTAssertEqual(rate.rawValue, expected["rate"] as? String, place)
        if let reason = expected["reason"] as? String {
          XCTAssertEqual(policy.lastTransitionReason, reason, place)
        }
      }
    }
  }

  private func atPlace(_ seconds: Double, speed: Double = 0) -> StationaryPolicyV2.Fix {
    .init(
      latitude: 27, longitude: 85, accuracyMeters: 4, speed: speed, speedAccuracy: 0.5,
      hasVerticalAccuracy: true, mocked: false, observedAtMs: start + seconds * 1_000)
  }

  private func coreMotion(_ type: String, _ confidence: Int, at seconds: Double)
    -> StationaryPolicyV2.Reading
  {
    .init(
      type: type, confidence: confidence, recordedAtMs: start + seconds * 1_000,
      source: StationaryPolicyV2.coreMotionSource)
  }

  /// Core Motion reports only changes, so silence after "walking" is no rest.
  func testAMovingReadingOfCoreMotionHoldsUntilItChanges() throws {
    let config = try XCTUnwrap(try fixture()["config"] as? [String: Any])
    var policy = StopSamplingPolicy(motion: try motion(config), adaptsStops: true)
    policy.countsSteps = true
    _ = policy.onReading(coreMotion("stationary", 100, at: 0), nowMs: start)
    for second in stride(from: 5.0, through: 95, by: 5) {
      _ = policy.onFix(atPlace(second), nowMs: start + second * 1_000)
    }
    XCTAssertEqual(policy.rate, .stop)
    _ = policy.onReading(coreMotion("walking", 100, at: 200), nowMs: start + 200_000)
    XCTAssertEqual(policy.rate, .moving)
    for second in stride(from: 205.0, through: 600, by: 5) {
      _ = policy.onFix(atPlace(second), nowMs: start + second * 1_000)
      XCTAssertEqual(policy.rate, .moving, "\(second)")
    }
    // The walk ends without a "stationary" reading: the patience starts now.
    _ = policy.onReading(coreMotion("unknown", 33, at: 601), nowMs: start + 601_000)
    for second in stride(from: 605.0, through: 690, by: 5) {
      _ = policy.onFix(atPlace(second), nowMs: start + second * 1_000)
      XCTAssertEqual(policy.rate, .moving, "\(second)")
    }
    _ = policy.onFix(atPlace(695), nowMs: start + 695_000)
    XCTAssertEqual(policy.rate, .stop)
    XCTAssertEqual(policy.lastTransitionReason, "returned_to_stop")
  }

  func testAsksForItsNextLookOnlyWhileTimeDecides() throws {
    let config = try XCTUnwrap(try fixture()["config"] as? [String: Any])
    var policy = StopSamplingPolicy(motion: try motion(config), adaptsStops: true)
    XCTAssertNil(policy.evaluationDelayMs(nowMs: start))
    _ = policy.onReading(coreMotion("stationary", 100, at: 0), nowMs: start)
    XCTAssertEqual(policy.evaluationDelayMs(nowMs: start), 5_000)
    for second in stride(from: 5.0, through: 90, by: 5) {
      _ = policy.onFix(atPlace(second), nowMs: start + second * 1_000)
    }
    XCTAssertEqual(policy.rate, .stop)
    XCTAssertEqual(policy.evaluationDelayMs(nowMs: start + 90_000), 600_000)
    XCTAssertEqual(policy.evaluate(nowMs: start + 690_000), .lowPower)
    XCTAssertNil(policy.evaluationDelayMs(nowMs: start + 690_000))
    // A hint of movement asks for the best accuracy for a minute.
    _ = policy.onReading(coreMotion("walking", 66, at: 700), nowMs: start + 700_000)
    XCTAssertEqual(policy.rate, .stop)
  }
}

/// What the service asks Core Location for at a stop.
final class StopSamplingServiceTests: ServiceTestCase {
  private var now = Date()

  override var clock: () -> Date { { [unowned self] in now } }

  private func fix(speed: Double = 0) -> CLLocation {
    CLLocation(
      coordinate: CLLocationCoordinate2D(latitude: 27, longitude: 85), altitude: 1300,
      horizontalAccuracy: 4, verticalAccuracy: 4, course: -1, speed: speed, timestamp: now)
  }

  private func note(_ type: String, _ confidence: Int) {
    service.noteReading(
      .init(
        type: type, confidence: confidence, recordedAtMs: now.timeIntervalSince1970 * 1_000,
        source: StationaryPolicyV2.coreMotionSource))
  }

  private func begin(samplingPolicy: Int) throws {
    let configuration = TrackingConfiguration(dictionary: [
      "accuracy": "high", "desiredAccuracy": "precised", "stationaryDesiredAccuracy": "precised",
      "stationaryIntervalMs": 15_000, "stationaryDistanceFilterMeters": 10,
      "motionPolicyVersion": 2, "samplingPolicyVersion": samplingPolicy,
      "requireAlwaysAuthorization": false,
    ])
    let result: Result<[String: Any], Error> = try answer {
      service.start(trackId: "route-1", configuration: configuration, completion: $0)
    }
    _ = try result.get()
    note("stationary", 100)
    for _ in 0..<20 {
      now.addTimeInterval(5)
      location.deliver(fix())
    }
    XCTAssertEqual(location.distanceFilter, 10, "at the stop")
  }

  func testALongStopNeedsLessAccuracyUntilSomethingMoves() throws {
    try begin(samplingPolicy: 3)
    XCTAssertEqual(location.desiredAccuracy, kCLLocationAccuracyBest)
    now.addTimeInterval(600)
    location.deliver(fix())
    XCTAssertEqual(location.desiredAccuracy, kCLLocationAccuracyNearestTenMeters)
    XCTAssertEqual(location.distanceFilter, 10)
    note("walking", 66)
    XCTAssertEqual(location.desiredAccuracy, kCLLocationAccuracyBest)
    XCTAssertEqual(location.distanceFilter, 10, "a hint, not yet a departure")
    now.addTimeInterval(1)
    note("walking", 100)
    XCTAssertEqual(location.desiredAccuracy, kCLLocationAccuracyBest)
    XCTAssertEqual(location.distanceFilter, kCLDistanceFilterNone)
    XCTAssertEqual(location.starts, 1, "one capture all along")
  }

  func testARouteOfAnEarlierVersionKeepsItsAccuracy() throws {
    try begin(samplingPolicy: 2)
    XCTAssertEqual(location.desiredAccuracy, kCLLocationAccuracyBestForNavigation)
    now.addTimeInterval(600)
    location.deliver(fix())
    XCTAssertEqual(location.desiredAccuracy, kCLLocationAccuracyBestForNavigation)
  }
}
