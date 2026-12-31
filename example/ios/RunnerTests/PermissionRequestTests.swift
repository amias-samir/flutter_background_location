import CoreLocation
import CoreMotion
import XCTest

@testable import flutter_background_location_tracker

/// Every permission request is answered, also when iOS says nothing.
final class PermissionRequestTests: ServiceTestCase {
  /// How long after a dialog the answer may take.
  private let limit: TimeInterval = 3

  /// Dart's staged request: exactly one permission.
  private func staged(_ key: String) -> PermissionRequest {
    var arguments: [String: Any] = [
      "location": false, "backgroundLocation": false, "activityRecognition": false,
      "notifications": false,
    ]
    arguments[key] = true
    return PermissionRequest(arguments: arguments)
  }

  /// Asks, lets the user `respond`, and returns the answer.
  private func ask(
    _ request: PermissionRequest,
    within limit: TimeInterval,
    respond: @escaping () -> Void
  ) throws -> [String: Any] {
    try answer(within: limit) {
      try service.requestPermissions(request, completion: $0)
      DispatchQueue.main.async(execute: respond)
    }
  }

  private func openAndCloseDialog() {
    center.post(name: UIApplication.willResignActiveNotification, object: nil)
    center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  func testWhileUsing() throws {
    location.authorization = .notDetermined
    let permissions = try ask(staged("location"), within: limit) { [self] in
      location.change { $0.authorization = .authorizedWhenInUse }
    }
    XCTAssertEqual(location.questions, ["whileUsing"])
    XCTAssertEqual(permissions["location"] as? String, "whileInUse")
    XCTAssertEqual(permissions["canRequestBackground"] as? Bool, true)
    XCTAssertEqual(notifications.questions, 0)
  }

  /// The setup hung here: iOS reports nothing when nothing changed.
  func testADialogClosedWithoutAnAnswer() throws {
    location.authorization = .notDetermined
    let permissions = try ask(staged("location"), within: limit) { [self] in
      openAndCloseDialog()
    }
    XCTAssertEqual(permissions["location"] as? String, "unknown")
  }

  func testKeepOnlyWhileUsing() throws {
    location.authorization = .authorizedWhenInUse
    let permissions = try ask(staged("backgroundLocation"), within: limit) { [self] in
      openAndCloseDialog()
    }
    XCTAssertEqual(location.questions, ["always"])
    XCTAssertEqual(permissions["backgroundLocation"] as? Bool, false)
    // iOS asks once, so the next step is Settings, and the text says so.
    XCTAssertEqual(permissions["canRequestBackground"] as? Bool, false)
    let message = try XCTUnwrap(permissions["message"] as? String)
    XCTAssertTrue(message.contains("app's settings"), message)
    XCTAssertFalse(message.contains("NSLocation"), message)
  }

  func testAQuestionIOSDoesNotShow() throws {
    location.authorization = .authorizedWhenInUse
    let permissions = try ask(
      staged("backgroundLocation"),
      within: PermissionDialogWatch.repeatedQuestionLimit + limit
    ) {}
    XCTAssertEqual(permissions["canRequestBackground"] as? Bool, false)
  }

  func testAlwaysGrantedLaterCanBeAskedForAgain() throws {
    location.authorization = .authorizedWhenInUse
    _ = try ask(staged("backgroundLocation"), within: limit) { [self] in openAndCloseDialog() }
    location.change { $0.authorization = .authorizedAlways }
    location.change { $0.authorization = .authorizedWhenInUse }
    let permissions: [String: Any] = try answer(service.permissionStatus(completion:))
    XCTAssertEqual(permissions["canRequestBackground"] as? Bool, true)
  }

  func testNotificationsAreAskedForAlone() throws {
    location.authorization = .notDetermined
    notifications.authorization = .notDetermined
    let permissions = try ask(staged("notifications"), within: limit) { [self] in
      // iOS says first whether it still can ask.
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
        self.notifications.answerQuestion(.authorized)
      }
    }
    XCTAssertEqual(notifications.questions, 1)
    XCTAssertEqual(location.questions, [])
    XCTAssertEqual(permissions["notificationGranted"] as? Bool, true)
    XCTAssertEqual(permissions["notificationRequiresSettings"] as? Bool, false)
    XCTAssertEqual(permissions["notificationRequired"] as? Bool, false)
  }

  func testRefusedNotificationsNeedSettingsAndBlockNothing() throws {
    notifications.authorization = .denied
    let permissions = try ask(staged("notifications"), within: limit) {}
    XCTAssertEqual(notifications.questions, 0)
    XCTAssertEqual(permissions["notificationGranted"] as? Bool, false)
    XCTAssertEqual(permissions["notificationRequiresSettings"] as? Bool, true)
    try start()
    XCTAssertEqual(state["lifecycle"] as? String, "tracking")
    XCTAssertEqual(notifications.questions, 0)
  }

  func testAnOlderRequestNeverAsksForNotifications() throws {
    location.authorization = .notDetermined
    notifications.authorization = .notDetermined
    let permissions = try ask(PermissionRequest(arguments: [:]), within: limit) { [self] in
      location.change { $0.authorization = .authorizedAlways }
    }
    XCTAssertEqual(permissions["location"] as? String, "always")
    XCTAssertEqual(location.questions, ["whileUsing"])
    XCTAssertEqual(notifications.questions, 0)
  }

  func testARequestWithNothingToAskIsAnsweredAtOnce() throws {
    let permissions = try ask(staged("location"), within: 1) {}
    XCTAssertEqual(location.questions, [])
    XCTAssertEqual(permissions["location"] as? String, "always")

    location.authorization = .denied
    let denied = try ask(PermissionRequest(arguments: [:]), within: 1) {}
    XCTAssertEqual(location.questions, [])
    XCTAssertEqual(denied["requiresSettings"] as? Bool, true)
  }

  func testOneRequestAtATime() throws {
    location.authorization = .notDetermined
    var refusal: String?
    _ = try ask(staged("location"), within: limit) { [self] in
      do {
        try service.requestPermissions(staged("location"), completion: { _ in })
      } catch {
        refusal = (error as? BackgroundLocationServiceError)?.code
      }
      location.change { $0.authorization = .denied }
    }
    XCTAssertEqual(refusal, "permission_request_in_progress")
    // The next one is welcome.
    _ = try ask(staged("location"), within: limit) {}
  }

  func testAStatusNeverWaitsForTheNotificationCentre() throws {
    notifications.answersReads = false
    let permissions: [String: Any] = try answer(within: 2, service.permissionStatus(completion:))
    XCTAssertEqual(permissions["notificationGranted"] as? Bool, false)
    XCTAssertEqual(permissions["location"] as? String, "always")
  }

  func testWhatARequestAsksFor() {
    let older = PermissionRequest(arguments: ["background": false, "motion": true])
    XCTAssertTrue(older.location)
    XCTAssertFalse(older.background)
    XCTAssertTrue(older.motion)
    XCTAssertFalse(older.notifications)

    let motion = staged("activityRecognition")
    XCTAssertFalse(motion.location)
    XCTAssertFalse(motion.background)
    XCTAssertTrue(motion.motion)
    XCTAssertFalse(motion.notifications)
  }

  // MARK: - Motion & Fitness

  /// Reading Core Motion without the text in Info.plist ends the app, and the
  /// first read asks the user.
  func testCoreMotionIsOnlyReadWhenItIsSafe() {
    func allowed(_ mayAsk: Bool, _ status: CMAuthorizationStatus, _ isDescribed: Bool) -> Bool {
      MotionAccess.isAllowed(mayAsk: mayAsk, status: status, isDescribed: isDescribed)
    }
    XCTAssertFalse(allowed(true, .authorized, false))
    XCTAssertFalse(allowed(true, .notDetermined, false))
    XCTAssertTrue(allowed(true, .notDetermined, true))
    XCTAssertFalse(allowed(false, .notDetermined, true))
    XCTAssertTrue(allowed(false, .authorized, true))
    XCTAssertFalse(allowed(true, .denied, true))
    XCTAssertFalse(allowed(true, .restricted, true))
  }
}

final class PermissionDialogWatchTests: XCTestCase {
  private let center = NotificationCenter()
  private var isCovered = false
  private lazy var watch = PermissionDialogWatch(center: center) { [unowned self] in isCovered }

  private func dialog(_ name: Notification.Name) { center.post(name: name, object: nil) }

  private func pass(_ seconds: TimeInterval) {
    let passed = expectation(description: "time passed")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { passed.fulfill() }
    wait(for: [passed], timeout: seconds + 5)
  }

  func testItWaitsForAsLongAsTheDialogIsOpen() {
    var closed = 0
    watch.begin(appearLimit: 0.2) { closed += 1 }
    dialog(UIApplication.willResignActiveNotification)
    pass(0.5)
    XCTAssertEqual(closed, 0)

    dialog(UIApplication.didBecomeActiveNotification)
    pass(PermissionDialogWatch.closedDelay + 0.3)
    XCTAssertEqual(closed, 1)
    // Once only.
    dialog(UIApplication.willResignActiveNotification)
    dialog(UIApplication.didBecomeActiveNotification)
    pass(PermissionDialogWatch.closedDelay + 0.3)
    XCTAssertEqual(closed, 1)
  }

  func testItGivesUpWhenNoDialogAppears() {
    var closed = 0
    watch.begin(appearLimit: 0.2) { closed += 1 }
    // The app becoming active is not a dialog that closed.
    dialog(UIApplication.didBecomeActiveNotification)
    XCTAssertEqual(closed, 0)
    pass(0.5)
    XCTAssertEqual(closed, 1)
  }

  func testItWaitsForADialogThatFollowedAnotherOneAtOnce() {
    var closed = 0
    isCovered = true
    watch.begin(appearLimit: 0.2) { closed += 1 }
    pass(0.8)
    XCTAssertEqual(closed, 0)

    isCovered = false
    dialog(UIApplication.didBecomeActiveNotification)
    pass(PermissionDialogWatch.closedDelay + 0.3)
    XCTAssertEqual(closed, 1)
  }

  func testAnAnswerThatArrivedAnotherWayEndsIt() {
    var closed = 0
    watch.begin(appearLimit: 0.2) { closed += 1 }
    watch.end()
    pass(0.5)
    XCTAssertEqual(closed, 0)
  }
}

final class DeviceReportTests: XCTestCase {
  func testItNamesThePhoneButNotItsOwner() throws {
    let report = DeviceReport.map()
    XCTAssertEqual(
      Set(report.keys),
      [
        "platform", "osVersion", "apiLevel", "manufacturer", "model", "lastExitReason",
        "lastExitAt", "recordingDays",
      ])
    XCTAssertEqual(report["platform"] as? String, "ios")
    XCTAssertEqual(report["manufacturer"] as? String, "Apple")
    XCTAssertTrue(try XCTUnwrap(report["model"] as? String).hasPrefix("iPhone"))
    XCTAssertTrue(report["lastExitReason"] is NSNull)
    XCTAssertTrue(report["lastExitAt"] is NSNull)
    XCTAssertTrue(JSONSerialization.isValidJSONObject(report))
    let texts = report.values.compactMap { $0 as? String }
    XCTAssertFalse(texts.contains(UIDevice.current.name))
  }
}

final class CaptureMeterTests: XCTestCase {
  private let minute: Int64 = 60_000
  private var defaults: UserDefaults!
  private var now: Int64 = 1_000_000
  private var wall: Int64 = 20_000 * 24 * 60 * 60_000

  override func setUp() {
    super.setUp()
    defaults = UserDefaults(suiteName: "meter")
    defaults.removePersistentDomain(forName: "meter")
  }

  private func makeMeter() -> CaptureMeter {
    CaptureMeter(userDefaults: defaults, now: { self.now }, wallMs: { self.wall })
  }

  private func pass(minutes: Int64) {
    now += minutes * minute
    wall += minutes * minute
  }

  private func day(
    _ epochDay: Int64, recordingMs: Int64, stopProfileMs: Int64, noticesDue: Int64 = 0,
    lateRenewals: Int64 = 0
  ) -> [String: Int64] {
    [
      "epochDay": epochDay, "recordingMs": recordingMs, "stopProfileMs": stopProfileMs,
      "noticesDue": noticesDue, "lateRenewals": lateRenewals,
    ]
  }

  func testItCountsRecordingAndStopsAndGoesOnAfterARestart() {
    let meter = makeMeter()
    pass(minutes: 30)
    meter.note(recording: true, stopProfile: false)
    pass(minutes: 20)
    meter.note(recording: true, stopProfile: true)
    pass(minutes: 10)
    meter.note(recording: false, stopProfile: true)
    pass(minutes: 60)
    meter.save()
    let next = makeMeter()
    next.note(recording: true, stopProfile: false)
    pass(minutes: 5)
    next.save()
    XCTAssertEqual(
      CaptureMeter.stored(in: defaults),
      [day(20_000, recordingMs: 35 * minute, stopProfileMs: 10 * minute)])
  }

  func testItCountsNoticesPushedBackLateAndReadsADayFromBeforeThem() {
    // As the version before these counts stored a day.
    defaults.set(
      [["epochDay": 19_999, "recordingMs": 5, "stopProfileMs": 1]],
      forKey: "flutter_background_location.recording_days")
    let meter = makeMeter()
    meter.note(recording: true, stopProfile: true)
    pass(minutes: 70)
    meter.noticePushedBack(due: true)
    meter.noticePushedBack(due: false)
    meter.noticePushedBack(due: false)
    meter.save()
    XCTAssertEqual(
      CaptureMeter.stored(in: defaults),
      [
        day(19_999, recordingMs: 5, stopProfileMs: 1),
        day(
          20_000, recordingMs: 70 * minute, stopProfileMs: 70 * minute, noticesDue: 1,
          lateRenewals: 2),
      ])
    XCTAssertTrue(JSONSerialization.isValidJSONObject(DeviceReport.map(userDefaults: defaults)))
  }

  func testErasingForgetsTheDaysAndCountsOnFromThere() {
    let meter = makeMeter()
    meter.note(recording: true, stopProfile: false)
    pass(minutes: 30)
    meter.save()
    XCTAssertEqual(CaptureMeter.stored(in: defaults).count, 1)

    meter.clear()
    XCTAssertTrue(CaptureMeter.stored(in: defaults).isEmpty)
    XCTAssertTrue((DeviceReport.map(userDefaults: defaults)["recordingDays"] as? [Any])?.isEmpty ?? false)
    // What is counted from then on belongs to whoever records next.
    pass(minutes: 10)
    meter.save()
    XCTAssertEqual(
      CaptureMeter.stored(in: defaults),
      [day(20_000, recordingMs: 10 * minute, stopProfileMs: 0)])
  }

  func testItKeepsAWeekAndDropsWhatItCannotRead() {
    let meter = makeMeter()
    meter.note(recording: true, stopProfile: false)
    for _ in 0..<12 {
      pass(minutes: 24 * 60)
      meter.save()
    }
    let days = CaptureMeter.stored(in: defaults)
    XCTAssertEqual(days.compactMap { $0["epochDay"] }, Array(20_006...20_012))
    XCTAssertTrue(JSONSerialization.isValidJSONObject(DeviceReport.map(userDefaults: defaults)))

    // Too little, not a day, and a value this version does not count.
    defaults.set(
      [
        ["epochDay": 1], "x",
        ["epochDay": 1, "recordingMs": 1, "stopProfileMs": 1, "elsewhere": 1],
      ], forKey: "flutter_background_location.recording_days")
    XCTAssertTrue(CaptureMeter.stored(in: defaults).isEmpty)
  }
}
