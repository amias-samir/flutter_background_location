import Foundation
import SQLite3

/// The file of the route database, which Dart opens.
enum RouteDatabaseFile {
  /// Runs before each open. A database SQLite cannot read would fail every
  /// open, and with it all tracking, so it is set aside and a new one starts.
  static func prepare(path: String) {
    let copy = DamagedDatabaseCopy(database: URL(fileURLWithPath: path))
    copy.deleteWhenExpired()
    if isDamaged(path) { try? copy.setAside() }
  }

  /// Only what SQLite itself calls damage counts: before the first unlock a
  /// healthy file cannot be opened either.
  private static func isDamaged(_ path: String) -> Bool {
    guard FileManager.default.fileExists(atPath: path) else { return false }
    var database: OpaquePointer?
    defer { sqlite3_close_v2(database) }
    var code = sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil)
    if code == SQLITE_OK {
      var query: OpaquePointer?
      code = sqlite3_prepare_v2(
        database, "SELECT count(*) FROM sqlite_master", -1, &query, nil)
      if code == SQLITE_OK { code = sqlite3_step(query) }
      sqlite3_finalize(query)
    }
    return [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xff)
  }

  /// Keeps the database out of iCloud and computer backups, or puts it back
  /// in when the host asks. The mark belongs to a file, and SQLite creates the
  /// log files again at every open, so it is set after each one.
  static func applyBackup(path: String, include: Bool) throws {
    let suffixes = ["", "-wal", "-shm", "-journal"]
    for file in suffixes + suffixes.map({ ".damaged" + $0 }) {
      var url = URL(fileURLWithPath: path + file)
      guard FileManager.default.fileExists(atPath: url.path) else { continue }
      var values = URLResourceValues()
      values.isExcludedFromBackup = !include
      try url.setResourceValues(values)
    }
  }
}
