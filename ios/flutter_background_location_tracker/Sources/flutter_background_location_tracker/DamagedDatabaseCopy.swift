import Foundation

/// The copy of a SQLite file that could no longer be read, kept beside the new
/// file that replaced it: what it holds may still be recovered by hand.
struct DamagedDatabaseCopy {
  /// How long the copy is kept.
  static let lifetime: TimeInterval = 30 * 24 * 60 * 60

  // SQLite finds a database's logs by name, so they move together.
  private static let fileSuffixes = ["", "-wal", "-journal"]
  /// Beside the copy: when it was set aside, as text. File timestamps are a
  /// required-reason API, so they are not read.
  private static let noteSuffix = ".set-aside"
  /// Beside a copy of the route database from the moment it is set aside until
  /// Dart has read every route out of it; Dart deletes it then. While it is
  /// there the copy does not get older: its routes are nowhere else.
  private static let unreadSuffix = ".unread"

  /// The file in use, not the copy.
  let database: URL
  var fileManager = FileManager.default
  /// How many copies came after this one.
  private(set) var number = 0

  init(database: URL, fileManager: FileManager = .default) {
    self.database = database
    self.fileManager = fileManager
  }

  /// Dart knows these names.
  var url: URL {
    switch number {
    case 0: return sibling(database, ".damaged")
    case 1: return sibling(database, Self.olderSuffix)
    default: return sibling(database, "\(Self.olderSuffix)-\(number)")
    }
  }

  private static let olderSuffix = ".damaged-older"

  /// The copy from `number` copies before the newest one; only the route
  /// database keeps them.
  private func olderCopy(_ number: Int) -> DamagedDatabaseCopy {
    var copy = self
    copy.number = number
    return copy
  }

  /// The older copies, the newest first: also one that moved on and left only
  /// its mark or its note. A number can be missing in between, when the app
  /// ended while the copies moved on.
  var older: [DamagedDatabaseCopy] {
    let first = database.lastPathComponent + Self.olderSuffix
    let names =
      (try? fileManager.contentsOfDirectory(
        atPath: database.deletingLastPathComponent().path)) ?? []
    let numbers = names.compactMap { name -> Int? in
      guard name.hasPrefix(first) else { return nil }
      // Without what belongs to a copy, such as ".unread".
      let rest = name.dropFirst(first.count).prefix { $0 != "." }
      return rest.isEmpty ? 1 : rest.first == "-" ? Int(rest.dropFirst()) : nil
    }
    return Set(numbers).sorted().map(olderCopy)
  }

  private var exists: Bool { fileManager.fileExists(atPath: url.path) }
  private var isUnread: Bool {
    exists && fileManager.fileExists(atPath: sibling(url, Self.unreadSuffix).path)
  }

  /// Makes room for the next copy: `previous` becomes the newest older one.
  /// The copies before it move on, up to the first place that is free or
  /// holds a copy whose routes were all read: one nobody has read is never
  /// replaced.
  func keep(_ previous: DamagedDatabaseCopy) {
    guard previous.exists else { return }
    var free = 1
    while olderCopy(free).isUnread { free += 1 }
    olderCopy(free).delete()
    for number in stride(from: free, to: 1, by: -1) {
      olderCopy(number).adopt(olderCopy(number - 1))
    }
    olderCopy(1).adopt(previous)
  }

  /// Takes over the older copies of `other` where none of these is replaced.
  func adoptOlder(of other: DamagedDatabaseCopy) {
    guard other.database != database else { return }
    for copy in other.older {
      var free = 1
      while olderCopy(free).exists { free += 1 }
      olderCopy(free).adopt(copy)
    }
  }

  private func sibling(_ url: URL, _ suffix: String) -> URL {
    url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + suffix)
  }

  /// When the copy was set aside; nil without one.
  func date() -> Date? {
    guard fileManager.fileExists(atPath: url.path) else { return nil }
    if let text = try? String(contentsOf: sibling(url, Self.noteSuffix), encoding: .utf8),
      let seconds = TimeInterval(text)
    {
      return Date(timeIntervalSince1970: seconds)
    }
    // The note could not be written then; the age counts from now.
    return writeNote()
  }

  @discardableResult
  private func writeNote() -> Date {
    let now = Date()
    try? Data(String(now.timeIntervalSince1970).utf8).write(
      to: sibling(url, Self.noteSuffix),
      options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
    )
    return now
  }

  /// Moves the database and its logs aside, replacing an older copy; `source`
  /// when they lie elsewhere. The database must be closed. `unread` is for a
  /// database somebody still has to read.
  func setAside(from source: URL? = nil, unread: Bool = false) throws {
    let source = source ?? database
    delete()
    // Shared memory only indexes the log and is rebuilt from it.
    try? fileManager.removeItem(at: sibling(source, "-shm"))
    // Before the copy: it is never there without its mark.
    if unread, fileManager.fileExists(atPath: source.path) { writeMark() }
    do {
      for suffix in Self.fileSuffixes {
        let file = sibling(source, suffix)
        guard fileManager.fileExists(atPath: file.path) else { continue }
        try fileManager.moveItem(at: file, to: sibling(url, suffix))
      }
    } catch {
      // The database stayed where it was: there is no copy to read.
      if !fileManager.fileExists(atPath: url.path) {
        try? fileManager.removeItem(at: sibling(url, Self.unreadSuffix))
      }
      throw error
    }
    if fileManager.fileExists(atPath: url.path) { writeNote() }
  }

  private func writeMark() {
    try? Data().write(
      to: sibling(url, Self.unreadSuffix),
      options: [.completeFileProtectionUntilFirstUserAuthentication]
    )
  }

  /// Takes over another copy, such as the one beside the database's previous
  /// place, unless there is one here. The mark goes first and the copy itself
  /// last: wherever this ends, a copy nobody has read has its mark, and an
  /// interrupted takeover goes on the next time.
  func adopt(_ other: DamagedDatabaseCopy) {
    guard other.url != url else { return }
    let otherMark = sibling(other.url, Self.unreadSuffix)
    guard fileManager.fileExists(atPath: other.url.path) else {
      // What a takeover left behind that was cut off once the copy had moved.
      try? fileManager.removeItem(at: otherMark)
      try? fileManager.removeItem(at: sibling(other.url, Self.noteSuffix))
      return
    }
    guard !fileManager.fileExists(atPath: url.path) else { return }
    if fileManager.fileExists(atPath: otherMark.path) {
      writeMark()
    } else {
      // Left by a copy that is gone; this one has been read.
      try? fileManager.removeItem(at: sibling(url, Self.unreadSuffix))
    }
    for suffix in [Self.noteSuffix] + Self.fileSuffixes.reversed() {
      let source = sibling(other.url, suffix)
      guard fileManager.fileExists(atPath: source.path) else { continue }
      // Left by a copy that is gone; moving never replaces a file.
      try? fileManager.removeItem(at: sibling(url, suffix))
      try? fileManager.moveItem(at: source, to: sibling(url, suffix))
    }
    // The copy could not move: it keeps its mark, and the next start goes on.
    guard !fileManager.fileExists(atPath: other.url.path) else { return }
    try? fileManager.removeItem(at: otherMark)
    // An interrupted takeover had moved the note already, and `date` wrote a
    // new one.
    try? fileManager.removeItem(at: sibling(other.url, Self.noteSuffix))
  }

  func delete() {
    for suffix in Self.fileSuffixes + ["-shm", Self.noteSuffix, Self.unreadSuffix] {
      try? fileManager.removeItem(at: sibling(url, suffix))
    }
  }

  func deleteWhenExpired() {
    guard fileManager.fileExists(atPath: url.path) else { return }
    if fileManager.fileExists(atPath: sibling(url, Self.unreadSuffix).path) {
      // Its time begins when it has been read.
      writeNote()
    } else if let date = date(), Date().timeIntervalSince(date) > Self.lifetime {
      delete()
    }
  }
}

/// Reads the rows of a damaged table around the pages nobody can read.
enum DamagedTableReader {
  // Enough to step around many damaged pages; a table whose root is damaged
  // fails everywhere and must not keep the caller waiting.
  private static let maximumFailures = 2_000

  /// Calls `read` for the row IDs in `rows`, in order. A range that throws is
  /// halved until the rows that cannot be read stand alone, so `read` can see
  /// a row twice.
  static func readAround(
    _ rows: ClosedRange<Int64>,
    read: (ClosedRange<Int64>) throws -> Void
  ) {
    var waiting = [rows]
    var failures = 0
    while failures < maximumFailures, let range = waiting.popLast() {
      do {
        try read(range)
      } catch {
        failures += 1
        guard range.lowerBound < range.upperBound else { continue }
        let middle = range.lowerBound + (range.upperBound - range.lowerBound) / 2
        waiting.append(middle + 1...range.upperBound)
        waiting.append(range.lowerBound...middle)
      }
    }
  }
}
