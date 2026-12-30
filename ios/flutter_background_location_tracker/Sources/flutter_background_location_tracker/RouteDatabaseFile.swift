import Foundation
import SQLite3

/// Where the route database lies and whether backups treat it as the host
/// asked: the answer to `prepareRouteDatabase` (`route_database_status`).
struct RouteDatabaseStatus: Equatable {
  enum Problem: String {
    /// Another connection has the database open.
    case openElsewhere = "open_elsewhere"
    /// SQLite could not write its log into the database.
    case logNotSettled = "log_not_settled"
    case renameFailed = "rename_failed"
    /// The phone was not unlocked since it was switched on.
    case protectedDataUnavailable = "protected_data_unavailable"
    case markFailed = "mark_failed"
    /// An empty database already lies in the new place.
    case emptyDatabaseInPlace = "empty_database_in_place"
  }

  /// The file to open.
  let path: String
  let backupProtected: Bool
  /// Why the file is not protected as asked.
  var reason: Problem?
  /// Why the database still lies in Documents.
  var keptReason: Problem?

  var map: [String: Any] {
    [
      "path": path,
      "backupProtected": backupProtected,
      "reason": reason?.rawValue ?? NSNull(),
      "keptReason": keptReason?.rawValue ?? NSNull(),
    ]
  }
}

/// The file of the route database, which Dart opens.
///
/// sqflite creates databases in Documents. An app can show that folder in
/// Files, where people can read and delete what is in it. So the database moves
/// once to a folder of its own in Application Support. Any doubt keeps it where
/// it is: a route in the wrong folder is better than a route nobody finds.
///
/// A database with damage is set aside and a new one starts, into which Dart
/// copies what it can still read.
enum RouteDatabaseFile {
  /// Moving and checking the file waits for the disk, so the plugin does it
  /// here, one call after the other.
  static let queue = DispatchQueue(
    label: "com.samir.flutter_background_location.route_database", qos: .userInitiated)

  private static let folderName = "flutter_background_location_routes"
  private static let logSuffixes = ["-wal", "-shm", "-journal"]
  private static let protection: [FileAttributeKey: Any] = [
    .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
  ]

  /// Runs before each open and returns the file to open for the database whose
  /// usual place is `path`. `baseDirectory` replaces Application Support, for
  /// tests.
  static func prepare(
    path: String,
    includeInBackup: Bool,
    baseDirectory: URL? = nil,
    defaults: UserDefaults = .standard,
    canRead: (URL) -> Bool = canRead
  ) -> RouteDatabaseStatus {
    let usual = URL(fileURLWithPath: path)
    let folder = folder(in: baseDirectory, includeInBackup: includeInBackup)
    // Without the folder everything happens in the usual place.
    let wanted = folder?.appendingPathComponent(usual.lastPathComponent) ?? usual
    let present = [wanted, usual].filter(exists)
    if let locked = present.first(where: { !canRead($0) }) {
      return RouteDatabaseStatus(
        path: (exists(wanted) ? wanted : locked).path,
        backupProtected: false,
        reason: .protectedDataUnavailable,
        keptReason: exists(wanted) ? nil : .protectedDataUnavailable
      )
    }

    let copy = DamagedDatabaseCopy(database: wanted)
    let usualCopy = DamagedDatabaseCopy(database: usual)
    for old in [copy, copy.older, usualCopy, usualCopy.older] { old.deleteWhenExpired() }
    // A database SQLite cannot read would fail every open, and with it all
    // tracking, so it is set aside and a new one starts.
    for file in present where isUnreadable(file) || hasDamage(file, defaults: defaults) {
      setAside(file, as: copy)
    }

    if usual.path != wanted.path, exists(usual) {
      if exists(wanted) {
        // An older version of the app ran in between and started a database of
        // its own. Neither is deleted.
        if hasRoutes(wanted) == false, hasRoutes(usual) == true {
          return finish(usual, includeInBackup: includeInBackup, kept: .emptyDatabaseInPlace)
        }
      } else if let problem = move(usual, to: wanted) {
        return finish(usual, includeInBackup: includeInBackup, kept: problem)
      }
    }
    if !exists(usual) {
      // The log was written into the database before it moved.
      for suffix in logSuffixes { try? FileManager.default.removeItem(at: usual + suffix) }
    }
    copy.adopt(usualCopy)
    copy.older.adopt(usualCopy.older)
    try? FileManager.default.setAttributes(protection, ofItemAtPath: wanted.path)
    return finish(
      wanted, includeInBackup: includeInBackup, kept: folder == nil ? .renameFailed : nil)
  }

  private static func finish(
    _ file: URL,
    includeInBackup: Bool,
    kept: RouteDatabaseStatus.Problem?
  ) -> RouteDatabaseStatus {
    let marked = (try? applyBackup(path: file.path, include: includeInBackup)) != nil
    return RouteDatabaseStatus(
      path: file.path,
      backupProtected: marked,
      reason: marked ? nil : .markFailed,
      keptReason: kept
    )
  }

  /// Protected like the journal's folder, and marked before a file lies in it.
  private static func folder(in baseDirectory: URL?, includeInBackup: Bool) -> URL? {
    guard
      let base = baseDirectory
        ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    else { return nil }
    let folder = base.appendingPathComponent(folderName, isDirectory: true)
    do {
      try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: protection)
      try? FileManager.default.setAttributes(protection, ofItemAtPath: folder.path)
      try? mark(folder, includeInBackup: includeInBackup)
      return folder
    } catch {
      return nil
    }
  }

  /// Moves the database without a moment in which a route could get lost:
  /// SQLite first writes its log into the database, and then a single file is
  /// left, which is renamed.
  private static func move(_ usual: URL, to wanted: URL) -> RouteDatabaseStatus.Problem? {
    if let problem = leaveLogMode(usual) { return problem }
    let unfinished = try? (usual + "-journal").resourceValues(forKeys: [.fileSizeKey]).fileSize
    if let unfinished, unfinished > 0 { return .logNotSettled }
    do {
      // Never replaces a file.
      try FileManager.default.moveItem(at: usual, to: wanted)
      return nil
    } catch {
      return .renameFailed
    }
  }

  /// SQLite leaves log mode only while no other connection has the database
  /// open. Dart turns the mode on again when it opens the file.
  private static func leaveLogMode(_ database: URL) -> RouteDatabaseStatus.Problem? {
    query(database, "PRAGMA journal_mode = DELETE") { code, statement in
      if code == SQLITE_ROW, let mode = sqlite3_column_text(statement, 0) {
        return String(cString: mode) == "delete" ? nil : .openElsewhere
      }
      return [SQLITE_BUSY, SQLITE_LOCKED].contains(code & 0xFF) ? .openElsewhere : .logNotSettled
    }
  }

  /// Nil when it cannot be told.
  private static func hasRoutes(_ database: URL) -> Bool? {
    query(database, "SELECT EXISTS(SELECT 1 FROM tracks)") { code, statement in
      switch code {
      case SQLITE_ROW: return sqlite3_column_int(statement, 0) == 1
      // No such table.
      case SQLITE_ERROR: return false
      default: return nil
      }
    }
  }

  /// Moves the closed, damaged database at `path` aside; true when its place is
  /// free.
  static func setAside(path: String) -> Bool {
    let database = URL(fileURLWithPath: path)
    guard exists(database) else {
      // Nothing is left to set aside, and the copies that are there stay
      // what they are: Dart may still have routes to read from them.
      for suffix in logSuffixes { try? FileManager.default.removeItem(at: database + suffix) }
      return true
    }
    setAside(database, as: DamagedDatabaseCopy(database: database))
    return !exists(database)
  }

  private static func setAside(_ database: URL, as copy: DamagedDatabaseCopy) {
    // Dart may still have routes to read from the copy before this one.
    for previous in [DamagedDatabaseCopy(database: database), copy] where exists(previous.url) {
      // A third one replaces the older one.
      previous.older.delete()
      copy.older.delete()
      copy.older.adopt(previous)
    }
    try? copy.setAside(from: database, unread: true)
    // Dart opens the copy without a log.
    if exists(copy.url) { _ = leaveLogMode(copy.url) }
  }

  /// Where it is kept when the database was last found healthy.
  private static func checkedKey(_ database: URL) -> String {
    "flutter_background_location_route_database_checked_at:\(database.lastPathComponent)"
  }
  static let checkInterval: TimeInterval = 24 * 60 * 60
  /// Read and checked in a fraction of a second.
  private static let maximumWaitingSize = 64 * 1_024 * 1_024

  /// Looks for damage before the database is opened, unless it is so large
  /// that the app would wait for it; `findsDamage` checks it afterwards.
  private static func hasDamage(_ database: URL, defaults: UserDefaults) -> Bool {
    let size = (try? database.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    return size <= maximumWaitingSize && findsDamage(database, defaults: defaults)
  }

  /// SQLite reads the whole file for it, so once a day is enough. False as well
  /// when it was checked within a day, or cannot be told.
  static func findsDamage(
    _ database: URL,
    defaults: UserDefaults = .standard,
    now: Date = Date()
  ) -> Bool {
    let checked = Date(timeIntervalSince1970: defaults.double(forKey: checkedKey(database)))
    // A clock that was set back checks again.
    if (0..<checkInterval).contains(now.timeIntervalSince(checked)) { return false }
    let healthy: Bool? = query(database, "PRAGMA quick_check(1)") { code, statement in
      if code == SQLITE_ROW, let answer = sqlite3_column_text(statement, 0) {
        return String(cString: answer).lowercased() == "ok"
      }
      return [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF) ? false : nil
    }
    if healthy == true { defaults.set(now.timeIntervalSince1970, forKey: checkedKey(database)) }
    return healthy == false
  }

  /// Only what SQLite itself calls damage counts: before the first unlock a
  /// healthy file cannot be opened either.
  private static func isUnreadable(_ database: URL) -> Bool {
    query(database, "SELECT count(*) FROM sqlite_master") { code, _ in
      [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF)
    }
  }

  /// Runs `sql` on an existing database and hands over the first result code
  /// that is not a success, or that of the first row.
  private static func query<T>(
    _ database: URL,
    _ sql: String,
    read: (Int32, OpaquePointer?) -> T
  ) -> T {
    var connection: OpaquePointer?
    var statement: OpaquePointer?
    defer {
      sqlite3_finalize(statement)
      sqlite3_close_v2(connection)
    }
    var code = sqlite3_open_v2(database.path, &connection, SQLITE_OPEN_READWRITE, nil)
    if code == SQLITE_OK { code = sqlite3_prepare_v2(connection, sql, -1, &statement, nil) }
    if code == SQLITE_OK { code = sqlite3_step(statement) }
    return read(code, statement)
  }

  /// Until the first unlock after the phone was switched on, iOS refuses to
  /// open a protected file, but it does say that it exists.
  private static func canRead(_ file: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
    handle.closeFile()
    return true
  }

  private static func exists(_ file: URL) -> Bool {
    FileManager.default.fileExists(atPath: file.path)
  }

  /// Keeps the database out of iCloud and computer backups, or puts it back
  /// in when the host asks. The mark belongs to a file, and SQLite creates the
  /// log files again at every open, so it is set after each one.
  static func applyBackup(path: String, include: Bool) throws {
    let database = URL(fileURLWithPath: path)
    let folder = database.deletingLastPathComponent()
    if folder.lastPathComponent == folderName { try mark(folder, includeInBackup: include) }
    let suffixes = [""] + logSuffixes
    for copy in ["", ".damaged", ".damaged-older"] {
      for suffix in suffixes where exists(database + copy + suffix) {
        try mark(database + copy + suffix, includeInBackup: include)
      }
    }
  }

  private static func mark(_ file: URL, includeInBackup: Bool) throws {
    var file = file
    var values = URLResourceValues()
    values.isExcludedFromBackup = !includeInBackup
    try file.setResourceValues(values)
  }
}

/// The file beside `file` whose name ends with `suffix`.
private func + (file: URL, suffix: String) -> URL {
  URL(fileURLWithPath: file.path + suffix)
}
