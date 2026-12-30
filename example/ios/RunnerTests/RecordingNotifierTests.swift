import XCTest

@testable import flutter_background_location_tracker

/// The notice that a recording may have stopped, pushed back while it runs.
final class RecordingNotifierTests: XCTestCase {
  private var now = Date(timeIntervalSince1970: 1_800_000_000)
  private let client = FakeNotificationClient()
  private lazy var notifier = RecordingNotifier(client: client, clock: { [unowned self] in now })

  private func pass(minutes: Double) { now += minutes * 60 }

  func testARunningRecordingPushesTheNoticeBack() {
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(client.shown, [.mayHaveStopped])
    XCTAssertEqual(client.delays, [15 * 60])

    // Not for every fix.
    pass(minutes: 4)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(client.shown.count, 1)

    pass(minutes: 2)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(client.delays, [15 * 60, 15 * 60])
  }

  func testAtAStopTheAppMaySleepLonger() {
    notifier.recordingRuns(atStop: false)
    notifier.recordingRuns(atStop: true)
    XCTAssertEqual(client.delays, [15 * 60, 60 * 60])
    // Leaving counts at once too: the longer delay would hide an end.
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(client.delays.last, 15 * 60)
  }

  func testAClockSetBackDoesNotStopThePushing() {
    notifier.recordingRuns(atStop: false)
    pass(minutes: -120)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(client.shown.count, 2)
  }

  func testAKnownReasonReplacesTheNoticeAtOnce() {
    notifier.recordingRuns(atStop: false)
    let handedOver = expectation(description: "handed over")
    notifier.show(.storageFull) { handedOver.fulfill() }
    wait(for: [handedOver], timeout: 5)
    XCTAssertEqual(client.pending, .storageFull)
    XCTAssertEqual(client.delays.last, RecordingNotifier.immediateDelay)

    // When it goes on, whatever was shown is out of date.
    let removals = client.deliveredRemovals
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(client.pending, .mayHaveStopped)
    XCTAssertEqual(client.deliveredRemovals, removals + 1)
  }

  func testARenewalThatCameLateIsCounted() {
    var seen: [RecordingNotifier.Lateness] = []
    notifier.onLate = { seen.append($0) }
    notifier.recordingRuns(atStop: false)
    // On time, give or take what a timer is late by.
    pass(minutes: 5.5)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(seen, [])

    // The app did not run for nine minutes. The notice was not due yet.
    pass(minutes: 9)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(seen, [.renewalLate])

    // Nor for twenty: the notice appeared, and going on erases it.
    pass(minutes: 20)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(seen, [.renewalLate, .noticeDue])
  }

  func testAtAStopTheNoticeIsDueLaterAlsoWhenTheStopEnds() {
    var seen: [RecordingNotifier.Lateness] = []
    notifier.onLate = { seen.append($0) }
    notifier.recordingRuns(atStop: true)
    // Leaving after 40 minutes asleep: the notice had the stop's hour.
    pass(minutes: 40)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(seen, [.renewalLate])

    notifier.recordingRuns(atStop: true)
    pass(minutes: 61)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(seen, [.renewalLate, .noticeDue])
  }

  func testANoticeShownOnPurposeOrAClockSetBackCountsAsNeither() {
    var seen: [RecordingNotifier.Lateness] = []
    notifier.onLate = { seen.append($0) }
    notifier.recordingRuns(atStop: false)
    notifier.show(.waiting(CaptureBlocker.locationServicesDisabled))
    pass(minutes: 30)
    notifier.recordingRuns(atStop: false)

    pass(minutes: -120)
    notifier.recordingRuns(atStop: false)

    pass(minutes: 30)
    notifier.clear()
    pass(minutes: 30)
    notifier.recordingRuns(atStop: false)
    XCTAssertEqual(seen, [])
  }

  func testPauseAndStopTakeTheNoticeBack() {
    notifier.recordingRuns(atStop: false)
    notifier.clear()
    XCTAssertNil(client.pending)
    XCTAssertGreaterThan(client.deliveredRemovals, 0)
  }

  /// The texts are the keys a host translates, so they must not change
  /// unnoticed, and nothing about the route belongs in them.
  func testTheTextsAreStable() {
    let texts: [(RecordingNotice, String, String)] = [
      (.mayHaveStopped, "Recording may have stopped", "Open the app to check your route."),
      (
        .waiting(CaptureBlocker.locationServicesDisabled), "Recording is waiting",
        "Location Services are off. Turn them on to continue your route."
      ),
      (
        .waiting(CaptureBlocker.preciseLocationRequired), "Recording is waiting",
        "Precise Location is off. Turn it on in Settings to continue your route."
      ),
      (
        .waiting(CaptureBlocker.foregroundLocationRequired), "Recording is waiting",
        "The app may not use your location. Allow it in Settings to continue your route."
      ),
      (.appClosed, "Recording stopped", "The app was closed. Open it to continue your route."),
      (
        .storageFull, "Recording stopped",
        "There is no storage space left. Free some space, then open the app to continue."
      ),
      (
        .notStored, "Recording stopped",
        "Your route could not be saved. Open the app to continue."
      ),
      (
        .askToContinue, "Continue recording?",
        "Your route has had no location for a long time. Open the app to continue or finish it."
      ),
    ]
    for (notice, title, body) in texts {
      XCTAssertEqual(notice.title, title)
      XCTAssertEqual(notice.body, body)
    }
  }
}
