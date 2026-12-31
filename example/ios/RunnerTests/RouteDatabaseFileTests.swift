import SQLite3
import XCTest

@testable import flutter_background_location_tracker

/// The route database moves once from Documents to a folder of its own, and
/// no route gets lost on the way.
final class RouteDatabaseFileTests: XCTestCase {
  private var directory: URL!
  private var suiteName: String!
  private var defaults: UserDefaults!
  private var documents: URL { directory.appendingPathComponent("Documents", isDirectory: true) }
  private var support: URL { directory.appendingPathComponent("Support", isDirectory: true) }
  private var folder: URL { support.appendingPathComponent("flutter_background_location_routes") }
  private var usual: URL { documents.appendingPathComponent("routes.sqlite") }
  private var wanted: URL { folder.appendingPathComponent("routes.sqlite") }

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
    suiteName = "fbl-route-database-tests-\(UUID().uuidString)"
    defaults = UserDefaults(suiteName: suiteName)
  }

  override func tearDownWithError() throws {
    defaults.removePersistentDomain(forName: suiteName)
    try FileManager.default.removeItem(at: directory)
  }

  @discardableResult
  private func prepare(
    includeInBackup: Bool = false,
    canRead: ((URL) -> Bool)? = nil
  ) -> RouteDatabaseStatus {
    guard let canRead else {
      return RouteDatabaseFile.prepare(
        path: usual.path, includeInBackup: includeInBackup, baseDirectory: support,
        defaults: defaults)
    }
    return RouteDatabaseFile.prepare(
      path: usual.path, includeInBackup: includeInBackup, baseDirectory: support,
      defaults: defaults, canRead: canRead)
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
    let note = URL(fileURLWithPath: wanted.path + ".damaged.set-aside")
    let longAgo = Date().timeIntervalSince1970 - DamagedDatabaseCopy.lifetime - 60
    // Nobody has read it yet: it stays, however long that takes, and its
    // thirty days begin anew.
    XCTAssertTrue(exists(wanted, ".damaged.unread"))
    try Data(String(longAgo).utf8).write(to: note)
    prepare()
    XCTAssertTrue(exists(wanted, ".damaged"))
    XCTAssertGreaterThan(
      try XCTUnwrap(TimeInterval(String(contentsOf: note, encoding: .utf8))), longAgo + 60)

    // Dart has read it to the end.
    try FileManager.default.removeItem(atPath: wanted.path + ".damaged.unread")
    prepare()
    XCTAssertTrue(exists(wanted, ".damaged"))
    try Data(String(longAgo).utf8).write(to: note)
    prepare()
    XCTAssertEqual(try files(in: folder), [])
  }

  func testACopyFromAnEarlierVersionCountsAsRead() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data([9]).write(to: URL(fileURLWithPath: wanted.path + ".damaged"))
    let longAgo = Date().timeIntervalSince1970 - DamagedDatabaseCopy.lifetime - 60
    try Data(String(longAgo).utf8)
      .write(to: URL(fileURLWithPath: wanted.path + ".damaged.set-aside"))
    prepare()
    XCTAssertEqual(try files(in: folder), [])
  }

  /// Overwrites the last page of a database.
  private func damageLastPage(_ file: URL) throws {
    let handle = try FileHandle(forUpdating: file)
    let size = try handle.seekToEnd()
    try handle.seek(toOffset: size - 4_096)
    try handle.write(contentsOf: Data(repeating: 0xA7, count: 4_096))
    try handle.close()
  }

  func testOneDamagedPageIsFoundBeforeTheDatabaseOpens() throws {
    let many = (0..<2_000).map { "route-\($0)" }
    let database = try create(usual, routes: many)
    _ = try database.value("PRAGMA wal_checkpoint(TRUNCATE)")
    database.close()
    try damageLastPage(usual)

    XCTAssertEqual(prepare().path, wanted.path)

    XCTAssertFalse(exists(wanted))
    XCTAssertTrue(exists(wanted, ".damaged"))
    // Dart reads the copy without a log.
    XCTAssertFalse(exists(wanted, ".damaged-wal"))
    XCTAssertEqual(
      try TestDatabase(URL(fileURLWithPath: wanted.path + ".damaged"))
        .value("SELECT id FROM tracks LIMIT 1"), "route-0")
  }

  func testAHealthyDatabaseIsCheckedOnceADay() throws {
    let many = (0..<2_000).map { "route-\($0)" }
    let database = try create(wanted, routes: many)
    _ = try database.value("PRAGMA wal_checkpoint(TRUNCATE)")
    database.close()
    let now = Date()
    XCTAssertFalse(RouteDatabaseFile.findsDamage(wanted, defaults: defaults, now: now))
    try damageLastPage(wanted)
    let later = now.addingTimeInterval(RouteDatabaseFile.checkInterval - 1)
    XCTAssertFalse(RouteDatabaseFile.findsDamage(wanted, defaults: defaults, now: later))
    // Every file counts for itself.
    let other = folder.appendingPathComponent("other.sqlite")
    try FileManager.default.copyItem(at: wanted, to: other)
    XCTAssertTrue(RouteDatabaseFile.findsDamage(other, defaults: defaults, now: later))
    let nextDay = now.addingTimeInterval(RouteDatabaseFile.checkInterval + 1)
    XCTAssertTrue(RouteDatabaseFile.findsDamage(wanted, defaults: defaults, now: nextDay))

    XCTAssertTrue(RouteDatabaseFile.setAside(path: wanted.path))
    XCTAssertFalse(exists(wanted))
    XCTAssertTrue(exists(wanted, ".damaged"))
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

  func testADatabaseThatIsGoneLeavesTheCopiesAsTheyAre() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for copy in [".damaged", ".damaged-older"] {
      try Data([9]).write(to: URL(fileURLWithPath: wanted.path + copy))
      try Data().write(to: URL(fileURLWithPath: wanted.path + copy + ".unread"))
    }
    let before = try files(in: folder)

    // Dart asks for it when the file has disappeared: nothing is damaged.
    XCTAssertTrue(RouteDatabaseFile.setAside(path: wanted.path))
    XCTAssertEqual(try files(in: folder), before)
  }

  func testATakeoverThatIsCutOffKeepsTheMarkWithTheCopy() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data([9]).write(to: URL(fileURLWithPath: usual.path + ".damaged"))
    try Data().write(to: URL(fileURLWithPath: usual.path + ".damaged.unread"))

    // Everything moves but the copy itself.
    let stuck = StuckFiles()
    stuck.stuck = usual.lastPathComponent + ".damaged"
    DamagedDatabaseCopy(database: wanted, fileManager: stuck)
      .adopt(DamagedDatabaseCopy(database: usual, fileManager: stuck))
    XCTAssertTrue(exists(usual, ".damaged"))
    XCTAssertTrue(exists(usual, ".damaged.unread"), "a copy nobody has read without its mark")

    DamagedDatabaseCopy(database: wanted).adopt(DamagedDatabaseCopy(database: usual))
    XCTAssertEqual(try files(in: documents), [])
    XCTAssertTrue(exists(wanted, ".damaged"))
    XCTAssertTrue(exists(wanted, ".damaged.unread"))

    // Cut off after the copy had moved: the old mark is all that is left.
    try Data().write(to: URL(fileURLWithPath: usual.path + ".damaged.unread"))
    DamagedDatabaseCopy(database: wanted).adopt(DamagedDatabaseCopy(database: usual))
    XCTAssertEqual(try files(in: documents), [])
    XCTAssertTrue(exists(wanted, ".damaged.unread"))
  }

  func testACopyThatWasReadStaysReadWhereItMovesTo() throws {
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data([9]).write(to: URL(fileURLWithPath: usual.path + ".damaged"))
    // Left there by a copy that is gone.
    try Data().write(to: URL(fileURLWithPath: wanted.path + ".damaged.unread"))

    DamagedDatabaseCopy(database: wanted).adopt(DamagedDatabaseCopy(database: usual))
    XCTAssertTrue(exists(wanted, ".damaged"))
    XCTAssertFalse(exists(wanted, ".damaged.unread"))
  }

  func testADatabaseThatCannotBeSetAsideLeavesNoMark() throws {
    try create(wanted, routes: ["a"]).close()
    let stuck = StuckFiles()
    stuck.stuck = wanted.lastPathComponent

    let copy = DamagedDatabaseCopy(database: wanted, fileManager: stuck)
    XCTAssertThrowsError(try copy.setAside(unread: true))
    XCTAssertTrue(exists(wanted))
    XCTAssertFalse(exists(wanted, ".damaged.unread"))
    XCTAssertFalse(exists(wanted, ".damaged.set-aside"))
  }

  func testASecondDamagedDatabaseDoesNotReplaceTheFirst() throws {
    func damaged(_ byte: UInt8) -> Data { Data(repeating: byte, count: 8_192) }
    func content(_ suffix: String) throws -> Data {
      try Data(contentsOf: URL(fileURLWithPath: wanted.path + suffix))
    }
    // The first one is still beside the place the database had before.
    try damaged(6).write(to: URL(fileURLWithPath: usual.path + ".damaged"))
    try damaged(7).write(to: usual)
    XCTAssertEqual(prepare().path, wanted.path)
    XCTAssertEqual(try files(in: documents), [])
    XCTAssertEqual(try content(".damaged"), damaged(7))
    XCTAssertEqual(try content(".damaged-older"), damaged(6))

    try damaged(8).write(to: wanted)
    XCTAssertTrue(prepare().backupProtected)
    XCTAssertEqual(try content(".damaged"), damaged(8))
    XCTAssertEqual(try content(".damaged-older"), damaged(7))
    XCTAssertEqual(
      try excluded(URL(fileURLWithPath: wanted.path + ".damaged-older")), true)

    let longAgo = Data(
      String(Date().timeIntervalSince1970 - DamagedDatabaseCopy.lifetime - 60).utf8)
    // Both wait to be read, and the mark went along with the older one.
    for copy in [".damaged", ".damaged-older"] {
      try longAgo.write(to: URL(fileURLWithPath: wanted.path + copy + ".set-aside"))
    }
    prepare()
    XCTAssertEqual(try content(".damaged"), damaged(8))
    XCTAssertEqual(try content(".damaged-older"), damaged(7))

    for copy in [".damaged", ".damaged-older"] {
      try FileManager.default.removeItem(atPath: wanted.path + copy + ".unread")
      try longAgo.write(to: URL(fileURLWithPath: wanted.path + copy + ".set-aside"))
    }
    prepare()
    XCTAssertEqual(try files(in: folder), [])
  }

  func testACopyNobodyHasReadIsNeverReplaced() throws {
    func damaged(_ byte: UInt8) -> Data { Data(repeating: byte, count: 8_192) }
    func content(_ suffix: String) throws -> Data {
      try Data(contentsOf: URL(fileURLWithPath: wanted.path + suffix))
    }
    let copies = [".damaged", ".damaged-older", ".damaged-older-2", ".damaged-older-3"]
    for byte in UInt8(1)...4 {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try damaged(byte).write(to: wanted)
      if byte == 4 {
        XCTAssertTrue(RouteDatabaseFile.setAside(path: wanted.path))
      } else {
        prepare()
      }
    }
    XCTAssertEqual(try copies.map(content), [4, 3, 2, 1].map(damaged))

    // They wait to be read, however long that takes, and stay out of backups.
    let longAgo = Data(
      String(Date().timeIntervalSince1970 - DamagedDatabaseCopy.lifetime - 60).utf8)
    for copy in copies {
      XCTAssertTrue(exists(wanted, copy + ".unread"), copy)
      try longAgo.write(to: URL(fileURLWithPath: wanted.path + copy + ".set-aside"))
    }
    prepare()
    XCTAssertEqual(try copies.map(content), [4, 3, 2, 1].map(damaged))
    for copy in copies {
      XCTAssertEqual(try excluded(URL(fileURLWithPath: wanted.path + copy)), true, copy)
    }

    // One that was read makes room for the next.
    try FileManager.default.removeItem(atPath: wanted.path + ".damaged-older-2.unread")
    try damaged(5).write(to: wanted)
    prepare()
    XCTAssertEqual(try copies.map(content), [5, 4, 3, 1].map(damaged))

    for copy in copies {
      try FileManager.default.removeItem(atPath: wanted.path + copy + ".unread")
      try longAgo.write(to: URL(fileURLWithPath: wanted.path + copy + ".set-aside"))
    }
    prepare()
    XCTAssertEqual(try files(in: folder), [])
  }

  func testCopiesFromBothPlacesComeTogether() throws {
    try create(usual, routes: ["a"]).close()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for (place, copy, byte) in [
      (wanted, ".damaged-older", UInt8(1)), (usual, ".damaged-older", 2),
      (usual, ".damaged-older-2", 3),
    ] {
      try Data([byte]).write(to: URL(fileURLWithPath: place.path + copy))
      try Data().write(to: URL(fileURLWithPath: place.path + copy + ".unread"))
    }
    prepare()
    XCTAssertEqual(try files(in: documents), [])
    for (copy, byte) in [("", UInt8(1)), ("-2", 2), ("-3", 3)] {
      let file = wanted.path + ".damaged-older" + copy
      XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data([byte]))
      XCTAssertTrue(FileManager.default.fileExists(atPath: file + ".unread"))
    }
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

  func testTheSizeOfTheExports() throws {
    XCTAssertEqual(ExportFolder.size(directoryName: "exports", documents: documents), 0)
    let exports = documents.appendingPathComponent("exports", isDirectory: true)
    try ExportFolder.prepare(path: exports.path, includeInBackup: false)
    try Data(count: 1_000).write(to: exports.appendingPathComponent("a.gpx"))
    try Data(count: 234).write(to: exports.appendingPathComponent("b.kml"))
    try Data(count: 5_000).write(to: documents.appendingPathComponent("of-the-host"))
    XCTAssertEqual(ExportFolder.size(directoryName: "exports", documents: documents), 1_234)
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

/// A file system in which one file cannot be moved.
private final class StuckFiles: FileManager {
  var stuck = ""

  override func moveItem(at source: URL, to destination: URL) throws {
    if source.lastPathComponent == stuck { throw CocoaError(.fileWriteNoPermission) }
    try super.moveItem(at: source, to: destination)
  }
}
