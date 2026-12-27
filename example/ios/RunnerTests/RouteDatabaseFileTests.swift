import SQLite3
import XCTest

@testable import flutter_background_location_tracker

/// The route database moves once from Documents to a folder of its own, and
/// no route gets lost on the way.
final class RouteDatabaseFileTests: XCTestCase {
  private var directory: URL!
  private var documents: URL { directory.appendingPathComponent("Documents", isDirectory: true) }
  private var support: URL { directory.appendingPathComponent("Support", isDirectory: true) }
  private var folder: URL { support.appendingPathComponent("flutter_background_location_routes") }
  private var usual: URL { documents.appendingPathComponent("routes.sqlite") }
  private var wanted: URL { folder.appendingPathComponent("routes.sqlite") }

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    try FileManager.default.removeItem(at: directory)
  }

  @discardableResult
  private func prepare(
    includeInBackup: Bool = false,
    canRead: ((URL) -> Bool)? = nil
  ) -> RouteDatabaseStatus {
    guard let canRead else {
      return RouteDatabaseFile.prepare(
        path: usual.path, includeInBackup: includeInBackup, baseDirectory: support)
    }
    return RouteDatabaseFile.prepare(
      path: usual.path, includeInBackup: includeInBackup, baseDirectory: support, canRead: canRead)
  }

  /// Creates a database as Dart does, in WAL mode.
  private func create(_ file: URL, routes: [String]) throws -> TestDatabase {
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    let database = try TestDatabase(file)
    _ = try database.value("PRAGMA journal_mode = WAL")
    try database.run("CREATE TABLE tracks(id TEXT)")
    for route in routes { try database.run("INSERT INTO tracks VALUES('\(route)')") }
    return database
  }

  private func routes(_ file: URL) throws -> String? {
    try TestDatabase(file).value(
      "SELECT coalesce(group_concat(id), '') FROM (SELECT id FROM tracks ORDER BY id)")
  }

  private func exists(_ file: URL, _ suffix: String = "") -> Bool {
    FileManager.default.fileExists(atPath: file.path + suffix)
  }

  private func files(in folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
  }

  private func excluded(_ file: URL) throws -> Bool? {
    // A new URL, because values are cached in the old one.
    try URL(fileURLWithPath: file.path)
      .resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
  }

  func testANewAppStartsInTheNewFolder() throws {
    let status = prepare()
    XCTAssertEqual(status.path, wanted.path)
    XCTAssertTrue(status.backupProtected)
    XCTAssertNil(status.reason)
    XCTAssertNil(status.keptReason)
    XCTAssertEqual(try excluded(folder), true)
    XCTAssertFalse(exists(wanted))
  }

  func testTheDatabaseMovesOnceWithEverythingInItsLog() throws {
    // Killed while the routes were still in the log: a copy of the open files.
    let running = try create(directory.appendingPathComponent("running.sqlite"), routes: ["a", "b"])
    for suffix in ["", "-wal", "-shm"] {
      try FileManager.default.copyItem(
        atPath: directory.appendingPathComponent("running.sqlite").path + suffix,
        toPath: usual.path + suffix)
    }
    running.close()

    let status = prepare()

    XCTAssertEqual(status.path, wanted.path)
    XCTAssertTrue(status.backupProtected)
    XCTAssertEqual(try files(in: documents), [])
    XCTAssertEqual(try routes(wanted), "a,b")
    XCTAssertEqual(try excluded(wanted), true)

    // The next start finds it there and changes nothing.
    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(try routes(wanted), "a,b")
  }

  func testADatabaseSomebodyHasOpenStays() throws {
    let open = try create(usual, routes: ["a"])

    let status = prepare()

    XCTAssertEqual(status.path, usual.path)
    XCTAssertEqual(status.keptReason, .openElsewhere)
    XCTAssertFalse(exists(wanted))
    // It is still kept out of backups where it is.
    XCTAssertTrue(status.backupProtected)
    XCTAssertEqual(try excluded(usual), true)
    XCTAssertEqual(try open.value("SELECT id FROM tracks"), "a")

    open.close()
    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(try routes(wanted), "a")
  }

  func testAKillBetweenAnyTwoStepsLosesNothing() throws {
    // After the folder was made and marked.
    try create(usual, routes: ["a"]).close()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(try routes(wanted), "a")

    // After the log was written into the database.
    try FileManager.default.removeItem(at: wanted)
    let settled = try create(usual, routes: ["b"])
    XCTAssertEqual(try settled.value("PRAGMA journal_mode = DELETE"), "delete")
    settled.close()
    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(try routes(wanted), "b")

    // After the rename: an old log left behind belongs to no database and
    // must never be read as part of a new one.
    for suffix in ["-wal", "-shm"] {
      try Data([1, 2, 3]).write(to: URL(fileURLWithPath: usual.path + suffix))
    }
    var values = URLResourceValues()
    values.isExcludedFromBackup = false
    var unmarked = wanted
    try unmarked.setResourceValues(values)
    let status = prepare()
    XCTAssertEqual(status.path, wanted.path)
    XCTAssertEqual(try files(in: documents), [])
    XCTAssertEqual(try routes(wanted), "b")
    XCTAssertEqual(try excluded(wanted), true)
  }

  func testAnEmptyDatabaseNeverHidesRoutes() throws {
    try create(usual, routes: ["a"]).close()
    try create(wanted, routes: []).close()

    let status = prepare()

    XCTAssertEqual(status.path, usual.path)
    XCTAssertEqual(status.keptReason, .emptyDatabaseInPlace)
    XCTAssertEqual(try routes(usual), "a")
    XCTAssertTrue(exists(wanted))
  }

  func testTheDatabaseInTheNewPlaceWinsAndTheOtherIsKept() throws {
    try create(usual, routes: ["old"]).close()
    try create(wanted, routes: ["new"]).close()

    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(try routes(wanted), "new")
    XCTAssertEqual(try routes(usual), "old")
  }

  func testNothingIsTouchedBeforeTheFirstUnlock() throws {
    try create(usual, routes: ["a"]).close()

    let status = prepare(canRead: { _ in false })

    XCTAssertEqual(status.path, usual.path)
    XCTAssertFalse(status.backupProtected)
    XCTAssertEqual(status.reason, .protectedDataUnavailable)
    XCTAssertEqual(try routes(usual), "a")
    XCTAssertFalse(exists(wanted))

    // A database that moved earlier is still the one to open.
    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(prepare(canRead: { _ in false }).path, wanted.path)
  }

  func testAFolderThatCannotBeMadeKeepsTheOldPlace() throws {
    try create(usual, routes: ["a"]).close()
    try Data([1]).write(to: support)

    let status = prepare()

    XCTAssertEqual(status.path, usual.path)
    XCTAssertEqual(status.keptReason, .renameFailed)
    XCTAssertTrue(status.backupProtected)
    XCTAssertEqual(try routes(usual), "a")

    // A damaged one is set aside there: it would fail every opening.
    try Data(repeating: 7, count: 8_192).write(to: usual)
    XCTAssertEqual(prepare().path, usual.path)
    XCTAssertFalse(exists(usual))
    XCTAssertTrue(exists(usual, ".damaged"))
  }

  func testAHostCanAskForBackups() throws {
    try create(usual, routes: ["a"]).close()
    XCTAssertTrue(prepare(includeInBackup: true).backupProtected)
    XCTAssertEqual(try excluded(folder), false)
    XCTAssertEqual(try excluded(wanted), false)

    XCTAssertTrue(prepare().backupProtected)
    XCTAssertEqual(try excluded(folder), true)
    XCTAssertEqual(try excluded(wanted), true)
  }

  func testADamagedDatabaseIsSetAsideForThirtyDays() throws {
    let damage = Data(repeating: 7, count: 8_192)
    try damage.write(to: usual)
    try Data([1]).write(to: URL(fileURLWithPath: usual.path + "-wal"))

    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(try files(in: documents), [])
    XCTAssertFalse(exists(wanted))
    XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: wanted.path + ".damaged")), damage)

    prepare()
    XCTAssertTrue(exists(wanted, ".damaged"))
    let longAgo = Date().timeIntervalSince1970 - DamagedDatabaseCopy.lifetime - 60
    try Data(String(longAgo).utf8)
      .write(to: URL(fileURLWithPath: wanted.path + ".damaged.set-aside"))
    prepare()
    XCTAssertEqual(try files(in: folder), [])
  }

  func testAnOlderDamagedCopyMovesAlong() throws {
    try create(usual, routes: ["a"]).close()
    try Data([9]).write(to: URL(fileURLWithPath: usual.path + ".damaged"))
    let setAside = Data(String(Date().timeIntervalSince1970 - 60).utf8)
    // The note went first, and then the process ended.
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try setAside.write(to: URL(fileURLWithPath: wanted.path + ".damaged.set-aside"))

    prepare()

    XCTAssertEqual(try files(in: documents), [])
    XCTAssertTrue(exists(wanted, ".damaged"))
    XCTAssertEqual(try routes(wanted), "a")
  }

  func testMarksTheDatabaseAndItsLogsAndCanBeUndone() throws {
    let log = URL(fileURLWithPath: usual.path + "-wal")
    let unrelated = documents.appendingPathComponent("host.sqlite")
    for file in [usual, log, unrelated] { try Data([1]).write(to: file) }

    try RouteDatabaseFile.applyBackup(path: usual.path, include: false)
    XCTAssertEqual(try excluded(usual), true)
    XCTAssertEqual(try excluded(log), true)
    XCTAssertEqual(try excluded(unrelated), false)
    // Documents belongs to the host.
    XCTAssertEqual(try excluded(documents), false)

    try RouteDatabaseFile.applyBackup(path: usual.path, include: true)
    XCTAssertEqual(try excluded(usual), false)
    XCTAssertEqual(try excluded(log), false)
  }

  func testExportsGetAFolderThatBackupsSkipUnlessAsked() throws {
    let exports = documents.appendingPathComponent("exports", isDirectory: true)
    try ExportFolder.prepare(path: exports.path, includeInBackup: false)
    try Data("route".utf8).write(to: exports.appendingPathComponent("route.gpx"))
    XCTAssertEqual(try excluded(exports), true)
    XCTAssertEqual(try excluded(documents), false)

    try ExportFolder.prepare(path: exports.path, includeInBackup: true)
    XCTAssertEqual(try excluded(exports), false)
    XCTAssertEqual(
      try Data(contentsOf: exports.appendingPathComponent("route.gpx")), Data("route".utf8))
  }

  func testTheAnswerForDart() {
    let status = RouteDatabaseStatus(
      path: "/a", backupProtected: false, reason: .markFailed, keptReason: .openElsewhere)
    XCTAssertEqual(status.map["path"] as? String, "/a")
    XCTAssertEqual(status.map["backupProtected"] as? Bool, false)
    XCTAssertEqual(status.map["reason"] as? String, "mark_failed")
    XCTAssertEqual(status.map["keptReason"] as? String, "open_elsewhere")
    XCTAssertTrue(
      RouteDatabaseStatus(path: "/a", backupProtected: true).map["reason"] is NSNull)
  }
}
