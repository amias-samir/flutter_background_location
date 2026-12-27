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
    let olderCopy = DamagedDatabaseCopy(database: usual)
    copy.deleteWhenExpired()
    olderCopy.deleteWhenExpired()
    // A database SQLite cannot read would fail every open, and with it all
    // tracking, so it is set aside and a new one starts.
    for file in present where isDamaged(file) { try? copy.setAside(from: file) }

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
    copy.adopt(olderCopy)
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

  /// Only what SQLite itself calls damage counts: before the first unlock a
  /// healthy file cannot be opened either.
  private static func isDamaged(_ database: URL) -> Bool {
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
    for suffix in suffixes + suffixes.map({ ".damaged" + $0 }) where exists(database + suffix) {
      try mark(database + suffix, includeInBackup: include)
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
