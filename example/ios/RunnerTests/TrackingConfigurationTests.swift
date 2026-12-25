import CoreLocation
import SQLite3
import XCTest

@testable import flutter_background_location_tracker

/// `samplingPolicyVersion`: parsing, persistence, and the moving stream it
/// selects.
final class RouteDatabaseFileTests: XCTestCase {
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: folder)
  }

  private func files() throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  func testAReadableDatabaseIsLeftAlone() throws {
    let path = folder.appendingPathComponent("routes.sqlite").path
    RouteDatabaseFile.prepare(path: path)
    XCTAssertEqual(try files(), [])

    var database: OpaquePointer?
    XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
    XCTAssertEqual(
      sqlite3_exec(database, "CREATE TABLE routes(id TEXT)", nil, nil, nil), SQLITE_OK)
    sqlite3_close(database)
    RouteDatabaseFile.prepare(path: path)
    XCTAssertEqual(try files(), ["routes.sqlite"])
  }

  func testADamagedDatabaseIsSetAsideForThirtyDays() throws {
    let path = folder.appendingPathComponent("routes.sqlite").path
    let damage = Data(repeating: 7, count: 8192)
    try damage.write(to: URL(fileURLWithPath: path))
    try Data([1]).write(to: URL(fileURLWithPath: path + "-wal"))

    RouteDatabaseFile.prepare(path: path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-wal"))
    let copy = URL(fileURLWithPath: path + ".damaged")
    XCTAssertEqual(try Data(contentsOf: copy), damage)

    RouteDatabaseFile.prepare(path: path)
    XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
    let longAgo = Date().timeIntervalSince1970 - DamagedDatabaseCopy.lifetime - 60
    try Data(String(longAgo).utf8)
      .write(to: URL(fileURLWithPath: copy.path + ".set-aside"))
    RouteDatabaseFile.prepare(path: path)
    XCTAssertEqual(try files(), [])
  }

  func testMarksTheDatabaseAndItsLogsAndCanBeUndone() throws {
    let database = folder.appendingPathComponent("routes.sqlite")
    let log = folder.appendingPathComponent("routes.sqlite-wal")
    let unrelated = folder.appendingPathComponent("host.sqlite")
    for file in [database, log, unrelated] { try Data([1]).write(to: file) }

    func excluded(_ file: URL) throws -> Bool? {
      // A new URL, because values are cached in the old one.
      try URL(fileURLWithPath: file.path)
        .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
    }

    try RouteDatabaseFile.applyBackup(path: database.path, include: false)
    XCTAssertEqual(try excluded(database), true)
    XCTAssertEqual(try excluded(log), true)
    XCTAssertEqual(try excluded(unrelated), false)

    try RouteDatabaseFile.applyBackup(path: database.path, include: true)
    XCTAssertEqual(try excluded(database), false)
    XCTAssertEqual(try excluded(log), false)
  }
}

final class TrackingConfigurationTests: XCTestCase {
  private func configuration(
    accuracy: Any = "precised",
    intervalMs: Double = 5_000,
    samplingPolicyVersion: Any? = 2
  ) -> TrackingConfiguration {
    var values: [String: Any] = ["desiredAccuracy": accuracy, "movingIntervalMs": intervalMs]
    values["samplingPolicyVersion"] = samplingPolicyVersion
    return TrackingConfiguration(dictionary: values)
  }

  func testAConfigurationWithoutTheKeyKeepsTheLegacySampling() {
    XCTAssertEqual(TrackingConfiguration.defaults.samplingPolicyVersion, 1)
    // As persisted before sampling policy 2.
    let legacy = TrackingConfiguration(dictionary: [
      "desiredAccuracy": NSNumber(value: kCLLocationAccuracyBestForNavigation),
      "movingIntervalMs": 5_000,
      "motionPolicyVersion": 2,
      "turnCaptureDegrees": 45,
    ])
    XCTAssertEqual(legacy.samplingPolicyVersion, 1)
    XCTAssertFalse(legacy.samplesUnfilteredMovingStream)
  }

  func testAValidVersionIsKeptThroughPersistenceAndJSON() throws {
    let custom = configuration()
    XCTAssertEqual(custom.samplingPolicyVersion, 2)
    XCTAssertEqual(custom.dictionary["samplingPolicyVersion"] as? Int, 2)

    // Resume and recovery rebuild the configuration from UserDefaults.
    let suiteName = "tracking-configuration-tests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    defaults.set(custom.dictionary, forKey: "configuration")
    let restored = TrackingConfiguration(
      dictionary: try XCTUnwrap(defaults.dictionary(forKey: "configuration"))
    )
    XCTAssertEqual(restored.samplingPolicyVersion, 2)
    XCTAssertTrue(restored.samplesUnfilteredMovingStream)

    let json = try JSONSerialization.data(withJSONObject: custom.dictionary)
    let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
    XCTAssertEqual(TrackingConfiguration(dictionary: decoded).samplingPolicyVersion, 2)
  }

  func testAnInvalidVersionKeepsTheLegacySampling() {
    let invalidValues: [Any] = [0, -1, "two", NSNull(), ["version": 2]]
    for invalid in invalidValues {
      XCTAssertEqual(
        configuration(samplingPolicyVersion: invalid).samplingPolicyVersion,
        1,
        "\(invalid)"
      )
    }
    XCTAssertEqual(configuration(samplingPolicyVersion: "2").samplingPolicyVersion, 2)
    // A newer version than this side knows samples with the newest it does.
    XCTAssertEqual(configuration(samplingPolicyVersion: 9).samplingPolicyVersion, 2)
  }

  func testOnlyHighAccuracyMovingCaptureSamplesAnUnfilteredStream() {
    XCTAssertTrue(configuration(accuracy: "precised").samplesUnfilteredMovingStream)
    XCTAssertTrue(configuration(accuracy: "high").samplesUnfilteredMovingStream)
    XCTAssertTrue(
      configuration(accuracy: NSNumber(value: kCLLocationAccuracyBest))
        .samplesUnfilteredMovingStream
    )
    XCTAssertFalse(configuration(accuracy: "medium").samplesUnfilteredMovingStream)
    XCTAssertFalse(configuration(accuracy: "low").samplesUnfilteredMovingStream)
    XCTAssertFalse(configuration(accuracy: NSNumber(value: 5.0)).samplesUnfilteredMovingStream)
    XCTAssertFalse(configuration(intervalMs: 1_000).samplesUnfilteredMovingStream)
    XCTAssertFalse(configuration(samplingPolicyVersion: 1).samplesUnfilteredMovingStream)
    XCTAssertFalse(configuration(samplingPolicyVersion: nil).samplesUnfilteredMovingStream)
  }

  /// Every Dart preset as `TrackingConfig.toMap()` sends it.
  func testOnlyTheHighAndPrecisedPresetsSampleAnUnfilteredStream() throws {
    let url = try XCTUnwrap(
      Bundle(for: Self.self).url(forResource: "dart_presets_v1", withExtension: "json"))
    let fixture = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let presets = try XCTUnwrap(fixture["presets"] as? [[String: Any]])
    XCTAssertEqual(presets.count, 4)
    for preset in presets {
      let name = try XCTUnwrap(preset["accuracy"] as? String)
      let expected = try XCTUnwrap(preset["expected"] as? [String: Any])
      let parsed = TrackingConfiguration(
        dictionary: try XCTUnwrap(preset["configuration"] as? [String: Any]))
      for configuration in [parsed, TrackingConfiguration(dictionary: parsed.dictionary)] {
        XCTAssertEqual(configuration.accuracyPreset, name)
        XCTAssertEqual(
          configuration.samplesUnfilteredMovingStream,
          expected["unfilteredMovingStream"] as? Bool,
          name
        )
        XCTAssertEqual(
          configuration.movingIntervalMs, expected["movingIntervalMs"] as? Double, name)
        XCTAssertEqual(
          configuration.movingDistanceFilterMeters,
          expected["movingDistanceFilterMeters"] as? Double,
          name
        )
      }
    }
  }
}
