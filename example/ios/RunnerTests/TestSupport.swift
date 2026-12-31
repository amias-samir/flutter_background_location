import CoreLocation
import SQLite3
import UserNotifications
import XCTest

@testable import flutter_background_location_tracker

/// Core Location as the test plays it.
final class FakeLocationProvider: LocationProvider {
  weak var delegate: CLLocationManagerDelegate?
  var desiredAccuracy: CLLocationAccuracy = 0
  var distanceFilter: CLLocationDistance = 0
  var activityType: CLActivityType = .other
  var pausesLocationUpdatesAutomatically = true
  var allowsBackgroundLocationUpdates = false
  var showsBackgroundLocationIndicator = false

  var servicesEnabled = true
  var authorization = CLAuthorizationStatus.authorizedAlways
  var isPrecise = true

  private(set) var isUpdating = false
  /// How often updates were started. In the background iOS may refuse it.
  private(set) var starts = 0
  /// Whether iOS would start the app again.
  private(set) var isMonitoring = false
  /// The permission questions asked.
  private(set) var questions: [String] = []

  func startUpdatingLocation() {
    isUpdating = true
    starts += 1
  }
  func stopUpdatingLocation() { isUpdating = false }
  func startMonitoringSignificantLocationChanges() { isMonitoring = true }
  func stopMonitoringSignificantLocationChanges() { isMonitoring = false }
  func requestWhenInUseAuthorization() { questions.append("whileUsing") }
  func requestAlwaysAuthorization() { questions.append("always") }

  /// Changes the access and reports it, as iOS does.
  func change(_ change: (FakeLocationProvider) -> Void) {
    change(self)
    delegate?.locationManagerDidChangeAuthorization?(CLLocationManager())
  }

  func deliver(_ locations: CLLocation...) {
    delegate?.locationManager?(CLLocationManager(), didUpdateLocations: locations)
  }
}

/// A notification centre that only remembers.
final class FakeNotificationClient: NotificationClient {
  var authorization = UNAuthorizationStatus.authorized
  /// False: a system call that never comes back.
  var answersReads = true
  private(set) var shown: [RecordingNotice] = []
  private(set) var delays: [TimeInterval] = []
  /// The notice that will appear, if nothing changes.
  private(set) var pending: RecordingNotice?
  private(set) var deliveredRemovals = 0
  private(set) var questions = 0
  private var answer: (() -> Void)?

  func schedule(
    _ notice: RecordingNotice,
    after delay: TimeInterval,
    completion: @escaping () -> Void
  ) {
    shown.append(notice)
    delays.append(delay)
    pending = notice
    // iOS answers on a queue of its own.
    DispatchQueue.global().async(execute: completion)
  }

  func cancelPending() { pending = nil }
  func removeDelivered() { deliveredRemovals += 1 }

  func readAuthorization(_ completion: @escaping (UNAuthorizationStatus) -> Void) {
    guard answersReads else { return }
    let authorization = authorization
    DispatchQueue.global().async { completion(authorization) }
  }

  func requestAuthorization(_ completion: @escaping () -> Void) {
    questions += 1
    answer = completion
  }

  /// The user answers the question.
  func answerQuestion(_ status: UNAuthorizationStatus) {
    authorization = status
    answer?()
    answer = nil
  }

  /// The notices other than the one a running recording keeps scheduled.
  var notices: [RecordingNotice] { shown.filter { $0 != .mayHaveStopped } }
}

/// A database file seen from outside the code under test.
final class TestDatabase {
  struct Failure: Error {
    let code: Int32
    let sql: String
  }

  private var handle: OpaquePointer?

  init(_ file: URL) throws {
    let code = sqlite3_open(file.path, &handle)
    guard code == SQLITE_OK else { throw Failure(code: code, sql: "open") }
  }

  deinit { close() }

  func close() {
    sqlite3_close(handle)
    handle = nil
  }

  func run(_ sql: String) throws {
    let code = sqlite3_exec(handle, sql, nil, nil, nil)
    guard code == SQLITE_OK else { throw Failure(code: code, sql: sql) }
  }

  /// The first column of the first row.
  func value(_ sql: String) throws -> String? {
    var statement: OpaquePointer?
    defer { sqlite3_finalize(statement) }
    let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
    guard code == SQLITE_OK else { throw Failure(code: code, sql: sql) }
    guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
    return sqlite3_column_text(statement, 0).map { String(cString: $0) }
  }
}

/// Remembers what a service sends to Dart.
final class StatusObserver: BackgroundLocationServiceDelegate {
  private(set) var statuses: [[String: Any]] = []
  private(set) var events: [[String: Any]] = []

  func backgroundLocationService(
    _ service: BackgroundLocationService, didReceiveLocation event: [String: Any]
  ) { events.append(event) }

  func backgroundLocationService(
    _ service: BackgroundLocationService, didReceiveActivity event: [String: Any]
  ) {}

  func backgroundLocationService(
    _ service: BackgroundLocationService, didChangeStatus status: [String: Any]
  ) { statuses.append(status) }
}

/// A service whose surroundings the test plays: Core Location, the pedometer,
/// notifications, and the files and settings that survive the process.
class ServiceTestCase: XCTestCase {
  private(set) var directory: URL!
  private(set) var defaults: UserDefaults!
  private var suiteName = ""
  private(set) var location: FakeLocationProvider!
  private(set) var notifications: FakeNotificationClient!
  private(set) var steps: FakeStepCountSource!
  private(set) var center: NotificationCenter!
  private(set) var service: BackgroundLocationService!
  private var observer: StatusObserver!

  /// Every status the current service sent.
  var statuses: [[String: Any]] { observer.statuses }
  var events: [[String: Any]] { observer.events }
  var marker: RecordingMarker { RecordingMarker(baseDirectory: directory) }
  var state: [String: Any] { service.stateMap() }
  /// The time as the service sees it.
  var clock: () -> Date { Date.init }

  override func setUpWithError() throws {
    try super.setUpWithError()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("fbl-service-\(UUID().uuidString)", isDirectory: true)
    suiteName = "fbl-service-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
    launch()
  }

  override func tearDownWithError() throws {
    service = nil
    location = nil
    defaults.removePersistentDomain(forName: suiteName)
    try? FileManager.default.removeItem(at: directory)
    try super.tearDownWithError()
  }

  var journalFile: URL {
    directory.appendingPathComponent("flutter_background_location/pending_locations.sqlite3")
  }

  /// Starts the app: a new process that finds the files and settings of the
  /// previous one. `prepare` changes the phone before the service sees it.
  func launch(
    prepare: (FakeLocationProvider) -> Void = { _ in },
    unlocked: @escaping () -> Bool = { true }
  ) {
    // The previous process is gone and hears nothing any more.
    location?.delegate = nil
    location = FakeLocationProvider()
    prepare(location)
    notifications = FakeNotificationClient()
    steps = FakeStepCountSource()
    center = NotificationCenter()
    let journal = NativeLocationJournal(baseDirectory: directory, busyTimeoutMs: 0)
    service = BackgroundLocationService(
      userDefaults: defaults,
      locationManager: location,
      locationJournalQueue: NativeLocationJournalQueue(journal: journal, wait: { _ in }),
      notifications: notifications,
      recordingMarker: marker,
      stepCounter: StepCounter(source: steps, permitted: { true }),
      notificationCenter: center,
      clock: clock,
      protectedDataAvailable: unlocked,
      // The simulator's own app may still be starting, which looks the same.
      isCovered: { false }
    )
    observer = StatusObserver()
    service.addObserver(observer)
  }

  /// Waits for the answer of an asynchronous call.
  func answer<T>(
    within limit: TimeInterval = 10,
    _ call: (@escaping (T) -> Void) throws -> Void
  ) throws -> T {
    let answered = expectation(description: "answered")
    var value: T?
    try call {
      value = $0
      answered.fulfill()
    }
    wait(for: [answered], timeout: limit)
    return try XCTUnwrap(value)
  }

  /// Lets everything already queued for the journal and the main thread run.
  func settle() {
    let settled = expectation(description: "settled")
    service.nativeJournalDiagnostic(performMaintenance: false) { _ in settled.fulfill() }
    wait(for: [settled], timeout: 10)
  }

  func configuration(_ mode: IOSTerminationRecoveryMode = .significantChange)
    -> TrackingConfiguration
  {
    TrackingConfiguration(dictionary: [
      "iosTerminationRecoveryMode": mode.rawValue,
      "motionPolicyVersion": 2,
      "samplingPolicyVersion": 2,
      "requireAlwaysAuthorization": false,
    ])
  }

  func start(_ trackId: String = "route-1", _ mode: IOSTerminationRecoveryMode = .significantChange)
    throws
  {
    let result: Result<[String: Any], Error> = try answer {
      service.start(trackId: trackId, configuration: configuration(mode), completion: $0)
    }
    _ = try result.get()
  }

  func initialize() throws {
    let result: Result<[String: Any], Error> = try answer(service.initialize(completion:))
    _ = try result.get()
  }

  private var fixNumber = 0

  /// A new fix at a place of its own.
  func fix(accuracy: Double = 5, altitude: Double = 100, at date: Date = Date()) -> CLLocation {
    fixNumber += 1
    return CLLocation(
      coordinate: CLLocationCoordinate2D(
        latitude: 0.001, longitude: 0.001 + Double(fixNumber) / 1_000),
      altitude: altitude,
      horizontalAccuracy: accuracy,
      verticalAccuracy: 5,
      course: 90,
      speed: 12,
      timestamp: date
    )
  }

  /// The journaled fixes, oldest first.
  func journaled() throws -> [[String: Any]] {
    let result: Result<[[String: Any]], Error> = try answer(service.pendingLocations(completion:))
    return try result.get()
  }
}
