import XCTest

@testable import flutter_background_location_tracker

/// Replays the lease contract Kotlin and the Dart test fake replay too.
final class NativeCommandCoordinatorTests: XCTestCase {
  func testTheCoordinatorFollowsTheSharedContract() throws {
    let url = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "command_lease_v1", withExtension: "json"))
    let contract = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let scenarios = try XCTUnwrap(contract["scenarios"] as? [[String: Any]])
    XCTAssertEqual(scenarios.count, 8)
    for scenario in scenarios { try replay(scenario) }
  }

  private func replay(_ scenario: [String: Any]) throws {
    let name = scenario["name"] as? String ?? ""
    let session = try XCTUnwrap(scenario["session"] as? [String: Any])
    // On iOS a failed session has always stopped capturing, so a live one
    // cannot exist there.
    if session["state"] as? String == "failed", session["live"] as? Bool == true { return }

    let suiteName = "fbl-lease-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let service = BackgroundLocationService(userDefaults: defaults)
    let coordinator = NativeCommandCoordinator()
    var tokens: [String: String] = [:]
    var permit: NativeCommandCoordinator.Permit?

    func apply(_ session: [String: Any]) {
      service.setSessionForTesting(
        lifecycle: session["state"] as? String ?? "idle",
        trackId: session["trackId"] as? String
      )
      if let token = session["token"] {
        defaults.set(
          token as? String, forKey: "flutter_background_location.session_control_token")
      }
    }

    func outcome(_ action: () throws -> String) throws -> String {
      do {
        return try action()
      } catch let rejection as NativeCommandCoordinator.Rejection {
        return rejection.code
      }
    }

    apply(session)
    let steps = try XCTUnwrap(scenario["steps"] as? [[String: Any]])
    for (index, step) in steps.enumerated() {
      let label = "\(name), step \(index + 1)"
      let engine = step["engine"] as? String ?? ""
      let expected = step["expect"] as? String
      switch step["op"] as? String {
      case "session":
        apply(step)
      case "release":
        coordinator.release(engineId: engine, engineLeaseToken: tokens.removeValue(forKey: engine))
      case "fail":
        coordinator.fail(try XCTUnwrap(permit))
      case "complete":
        let revision = try coordinator.complete(service: service, permit: XCTUnwrap(permit))
        XCTAssertEqual(revision, (step["expectRevision"] as? NSNumber)?.int64Value, label)
      case "acquire":
        let result = try outcome {
          tokens[engine] = try coordinator.acquire(
            service: service,
            engineId: engine,
            trackId: step["trackId"] as? String ?? "",
            sessionControlToken: step["token"] as? String ?? ""
          ).engineLeaseToken
          return "ok"
        }
        XCTAssertEqual(result, expected, label)
      case "begin":
        let result = try outcome {
          var arguments: [String: Any] = [
            "sessionControlToken": step["token"] ?? "",
            "trackId": step["trackId"] ?? "",
            "commandId": step["commandId"] ?? "",
            "expectedCommandRevision": step["revision"] ?? -1,
          ]
          arguments["engineLeaseToken"] = tokens[engine]
          let reserved = try coordinator.begin(
            service: service, engineId: engine, arguments: arguments)
          permit = reserved
          return reserved.replayed ? "replayed" : "ok"
        }
        XCTAssertEqual(result, expected, label)
      default:
        XCTFail("Unknown op in \(label)")
      }
    }
  }
}

/// Fix times against the capture they belong to and the phone's clock.
final class FixCaptureTimeTests: XCTestCase {
  private let start = Date(timeIntervalSince1970: 1_800_000_000)

  private func predates(_ fix: TimeInterval, now: TimeInterval) -> Bool {
    FixCaptureTime.predatesCapture(
      fixAt: start.addingTimeInterval(fix),
      captureStartedAt: start,
      now: start.addingTimeInterval(now)
    )
  }

  func testACachedFixFromBeforeTheStartIsNotPartOfTheRoute() {
    XCTAssertTrue(predates(-240, now: 1))
    XCTAssertTrue(predates(-3, now: 1))
    // The fix being acquired when Start was tapped is.
    XCTAssertFalse(predates(-1, now: 1))
    XCTAssertFalse(predates(4, now: 5))
    XCTAssertFalse(
      FixCaptureTime.predatesCapture(fixAt: start, captureStartedAt: nil, now: start))
  }

  func testANewFixAfterTheClockWasSetBackIsKept() {
    XCTAssertFalse(predates(-1_800, now: -1_799))
  }

  func testTheClockMovedBackWhenTheLastFixIsInTheFuture() {
    XCTAssertTrue(
      FixCaptureTime.clockMovedBack(previousFixAt: start, now: start.addingTimeInterval(-1_800)))
    XCTAssertFalse(
      FixCaptureTime.clockMovedBack(previousFixAt: start, now: start.addingTimeInterval(-1)))
    XCTAssertFalse(
      FixCaptureTime.clockMovedBack(previousFixAt: start, now: start.addingTimeInterval(300)))
  }
}
