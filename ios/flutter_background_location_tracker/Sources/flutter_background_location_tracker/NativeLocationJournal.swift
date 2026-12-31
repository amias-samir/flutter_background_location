import Foundation
import SQLite3

enum NativeLocationJournalError: LocalizedError {
  case fileSystem(String)
  case database(operation: String, code: Int32, message: String)
  case capacity(current: Int, maximum: Int)
  /// The phone has no storage space left.
  case storageFull
  case invalidEvent(String)
  case corruptEvent(String)
  case invalidCursor

  var errorDescription: String? {
    switch self {
    case .fileSystem(let message):
      return "Location journal file-system error: \(message)"
    case .database(let operation, let code, let message):
      return "Location journal \(operation) failed (SQLite \(code)): \(message)"
    case .capacity(let current, let maximum):
      return "Location journal is full (\(current)/\(maximum) pending fixes)."
    case .storageFull:
      return "The phone has no storage space left for new fixes."
    case .invalidEvent(let message):
      return "Location journal rejected an invalid event: \(message)"
    case .corruptEvent(let message):
      return "Location journal contains a corrupt event: \(message)"
    case .invalidCursor:
      return "The native location-journal cursor is invalid."
    }
  }

  var isInvalidEvent: Bool {
    if case .invalidEvent = self { return true }
    return false
  }

  /// Whether the same operation can succeed a moment later: the file is busy,
  /// or the phone is short of space or memory.
  var isTransient: Bool {
    switch self {
    case .capacity, .invalidEvent, .invalidCursor:
      return false
    case .fileSystem, .database, .storageFull, .corruptEvent:
      return true
    }
  }

  /// Whether the file itself is damaged, so every later attempt fails too.
  /// A locked phone or a full disk is not damage.
  var isDamage: Bool {
    switch self {
    case .corruptEvent:
      return true
    case .database(_, let code, _):
      return [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xFF)
    default:
      return false
    }
  }
}

/// Names a platform error by domain and code only. Platform descriptions can
/// carry container paths, payload fragments, or identifiers, so package errors
/// and status messages never echo them.
func redactedErrorSummary(_ error: Error) -> String {
  let nsError = error as NSError
  return "\(nsError.domain) \(nsError.code)"
}

struct NativeLocationJournalAcknowledgement {
  let deleted: Int
  let remaining: Int
}

struct NativeLocationJournalPage {
  let events: [[String: Any]]
  let nextCursor: String?
  let hasMore: Bool
  let encodedBytes: Int
  let remainingCount: Int

  var map: [String: Any] {
    var values: [String: Any] = [
      "events": events,
      "hasMore": hasMore,
      "encodedBytes": encodedBytes,
      "remainingCount": remainingCount,
    ]
    if let nextCursor {
      values["nextCursor"] = nextCursor
    }
    return values
  }
}

/// Serializes all SQLite journal work away from the Core Location/main thread.
///
/// What recording depends on (opening the journal, and storing fixes) is tried
/// again after a passing error. Reads, acknowledgements and deletions are not:
/// their caller hears about the error at once and can ask again.
final class NativeLocationJournalQueue {
  /// How long to wait before each further attempt.
  static let retryDelays: [TimeInterval] = [0.1, 1, 3]

  private let journal: NativeLocationJournal
  private let queue: DispatchQueue
  private let callbackQueue: DispatchQueue
  private let wait: (TimeInterval) -> Void

  init(
    journal: NativeLocationJournal,
    callbackQueue: DispatchQueue = .main,
    wait: @escaping (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
  ) {
    self.journal = journal
    self.callbackQueue = callbackQueue
    self.wait = wait
    queue = DispatchQueue(
      label: "com.samir.flutter_background_location.native_location_journal",
      qos: .utility
    )
  }

  func prepare(completion: @escaping (Result<Int, Error>) -> Void) {
    execute(retrying: true, completion: completion) {
      try self.journal.prepare()
    }
  }

  func ensureCapacityForCapture(completion: @escaping (Result<Int, Error>) -> Void) {
    execute(retrying: true, completion: completion) {
      try self.journal.ensureCapacityForCapture()
    }
  }

  func append(
    _ event: [String: Any],
    completion: @escaping (Result<Int, Error>) -> Void
  ) {
    execute(retrying: true, completion: completion) {
      try self.journal.append(event)
    }
  }

  /// Appends one Core Location callback's events in a single transaction; see
  /// ``NativeLocationJournal/appendAll(_:)``.
  func appendAll(
    _ events: [[String: Any]],
    completion: @escaping (Result<[Result<Int, Error>], Error>) -> Void
  ) {
    execute(retrying: true, completion: completion) {
      try self.journal.appendAll(events)
    }
  }

  func pendingLocations(completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    execute(completion: completion) {
      try self.journal.pendingLocations()
    }
  }

  func pendingLocationPage(
    cursor: String?,
    maxRecords: Int,
    maxEncodedBytes: Int,
    completion: @escaping (Result<NativeLocationJournalPage, Error>) -> Void
  ) {
    execute(completion: completion) {
      try self.journal.pendingLocationPage(
        cursor: cursor,
        maxRecords: maxRecords,
        maxEncodedBytes: maxEncodedBytes
      )
    }
  }

  func diagnostic(
    performMaintenance: Bool,
    completion: @escaping ([String: Any]) -> Void
  ) {
    queue.async { [callbackQueue] in
      let diagnostic: [String: Any]
      do {
        diagnostic = try self.journal.diagnostic(
          performMaintenance: performMaintenance
        )
      } catch {
        diagnostic = NativeLocationJournal.failureDiagnostic(error)
      }
      callbackQueue.async {
        completion(diagnostic)
      }
    }
  }

  func acknowledge(
    eventIds: [String],
    completion: @escaping (Result<NativeLocationJournalAcknowledgement, Error>) -> Void
  ) {
    execute(completion: completion) {
      try self.journal.acknowledge(eventIds: eventIds)
    }
  }

  func deleteTrack(
    trackId: String,
    completion: @escaping (Result<Int, Error>) -> Void
  ) {
    execute(completion: completion) {
      try self.journal.deleteTrack(trackId: trackId)
    }
  }

  /// How many fixes of a route each capture generation has journaled.
  func fixCounts(
    trackId: String,
    completion: @escaping (Result<[[String: Any]], Error>) -> Void
  ) {
    execute(completion: completion) {
      try self.journal.fixCounts(trackId: trackId)
    }
  }

  /// Runs after all journal tasks enqueued before the call have completed.
  func fence(completion: @escaping () -> Void) {
    queue.async { [callbackQueue] in
      callbackQueue.async(execute: completion)
    }
  }

  /// A repeated operation holds the queue, so fixes stay in order.
  private func execute<T>(
    retrying: Bool = false,
    completion: @escaping (Result<T, Error>) -> Void,
    operation: @escaping () throws -> T
  ) {
    queue.async { [callbackQueue, journal, wait] in
      var result = Result(catching: operation)
      for delay in retrying ? Self.retryDelays : [] {
        guard case .failure(let error) = result,
          (error as? NativeLocationJournalError)?.isTransient ?? true
        else { break }
        wait(delay)
        // Whatever went wrong may be stuck in the open connection.
        journal.close()
        result = Result(catching: operation)
      }
      let final = result
      callbackQueue.async {
        completion(final)
      }
    }
  }
}

/// Durable handoff between Core Location and Dart persistence.
///
/// Rows are never aged out or evicted. They leave this database only after
/// Dart explicitly acknowledges their stable event IDs.
final class NativeLocationJournal {
  static let maximumPendingEvents = 25_000

  private static let directoryName = "flutter_background_location"
  private static let databaseName = "pending_locations.sqlite3"
  private static let maximumPayloadBytes = 64 * 1_024
  private static let maximumPageRecords = 250
  // Leaves conservative headroom for StandardMessageCodec map/list keys.
  private static let maximumPageBytes = 900 * 1_024
  private static let requestedPageSize = 4_096
  static let maximumDatabaseBytes = 64 * 1_024 * 1_024
  static let maximumFixCountGenerations = 200

  private let fileManager: FileManager
  private let baseDirectory: URL?
  private let maximumBytes: Int
  private let busyTimeoutMs: Int32
  private var database: OpaquePointer?
  private var pendingCount = 0
  private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  /// `baseDirectory` replaces Application Support, for tests.
  init(
    fileManager: FileManager = .default,
    baseDirectory: URL? = nil,
    maximumBytes: Int = maximumDatabaseBytes,
    busyTimeoutMs: Int32 = 2_500
  ) {
    self.fileManager = fileManager
    self.baseDirectory = baseDirectory
    self.maximumBytes = maximumBytes
    self.busyTimeoutMs = busyTimeoutMs
  }

  static func failureDiagnostic(_ error: Error) -> [String: Any] {
    [
      "platform": "ios",
      "healthy": false,
      "opened": false,
      "databaseName": databaseName,
      "errorType": String(describing: type(of: error)),
      "errorMessage": error is NativeLocationJournalError
        ? error.localizedDescription
        : "The native location journal failed (\(redactedErrorSummary(error))).",
    ]
  }

  deinit {
    close()
  }

  /// Closes the file; the next operation opens it again.
  func close() {
    if let database { sqlite3_close_v2(database) }
    database = nil
  }

  @discardableResult
  func prepare() throws -> Int {
    if database != nil { return pendingCount }
    do {
      return try open()
    } catch let error as NativeLocationJournalError where error.isDamage {
      try replaceDamagedFile()
      return pendingCount
    }
  }

  /// Runs `operation`. If the file turns out to be damaged, its readable
  /// fixes move to a fresh journal and `operation` runs once more: every
  /// read and write would fail from here on, and with it every opening of
  /// the app.
  private func repairingDamage<T>(_ operation: () throws -> T) throws -> T {
    do {
      return try operation()
    } catch let error as NativeLocationJournalError where error.isDamage {
      try replaceDamagedFile()
      return try operation()
    }
  }

  /// The damaged journal kept beside the new one, unless a route's native
  /// data is deleted earlier.
  private func damagedCopy() throws -> DamagedDatabaseCopy {
    DamagedDatabaseCopy(database: try journalFileURL(), fileManager: fileManager)
  }

  /// Sets the damaged file aside and copies the fixes still readable in it to
  /// a new one, with their sequence.
  private func replaceDamagedFile() throws {
    close()
    let damaged = try damagedCopy()
    do {
      try damaged.setAside()
    } catch {
      throw NativeLocationJournalError.fileSystem(
        "the damaged journal could not be set aside (\(redactedErrorSummary(error)))."
      )
    }
    try open()
    salvage(from: damaged.url)
    pendingCount = try queryCount()
  }

  /// Best effort: rows on unreadable pages, and rows that no longer decode,
  /// are left behind.
  private func salvage(from damaged: URL) {
    var source: OpaquePointer?
    defer { sqlite3_close_v2(source) }
    guard sqlite3_open_v2(damaged.path, &source, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK
    else { return }
    salvageFixCounts(from: source)
    var query: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        source,
        """
        SELECT sequence, event_id, track_id, payload, captured_at_ms, created_at_ms
        FROM pending_locations WHERE sequence BETWEEN ? AND ? ORDER BY sequence
        """,
        -1, &query, nil) == SQLITE_OK, let rows = query
    else { return }
    defer { sqlite3_finalize(rows) }
    try? transaction {
      let insert = try prepareStatement(
        """
        INSERT OR IGNORE INTO pending_locations(
          sequence, event_id, track_id, payload, captured_at_ms, created_at_ms
        ) VALUES (?, ?, ?, ?, ?, ?)
        """,
        operation: "prepare salvage"
      )
      defer { sqlite3_finalize(insert) }
      // The last row's page can be a damaged one, so its number is not asked.
      DamagedTableReader.readAround(1...(Int64(1) << 40)) { range in
        defer { sqlite3_reset(rows) }
        sqlite3_bind_int64(rows, 1, range.lowerBound)
        sqlite3_bind_int64(rows, 2, range.upperBound)
        while true {
          let step = sqlite3_step(rows)
          if step == SQLITE_DONE { return }
          guard step == SQLITE_ROW else {
            throw NativeLocationJournalError.database(
              operation: "salvage", code: step, message: "unreadable page")
          }
          guard decodeEvent(from: rows) != nil else { continue }
          for column in Int32(0)..<6 {
            sqlite3_bind_value(insert, column + 1, sqlite3_column_value(rows, column))
          }
          _ = sqlite3_step(insert)
          sqlite3_reset(insert)
          sqlite3_clear_bindings(insert)
        }
      }
    }
  }

  /// Best effort: without them the counts start again at the next fix, which
  /// never makes a route look incomplete.
  private func salvageFixCounts(from source: OpaquePointer?) {
    var rows: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        source,
        """
        SELECT track_id, capture_generation_id, fix_count
        FROM capture_fix_counts ORDER BY sequence
        """,
        -1, &rows, nil) == SQLITE_OK, let rows
    else { return }
    defer { sqlite3_finalize(rows) }
    try? transaction {
      while sqlite3_step(rows) == SQLITE_ROW {
        try run(
          """
          INSERT OR IGNORE INTO capture_fix_counts(
            track_id, capture_generation_id, fix_count
          ) VALUES (?, ?, ?)
          """,
          operation: "salvage fix counts"
        ) { statement in
          for column in Int32(0)..<3 {
            sqlite3_bind_value(statement, column + 1, sqlite3_column_value(rows, column))
          }
        }
      }
    }
  }

  @discardableResult
  private func open() throws -> Int {
    let fileURL = try journalFileURL()
    let exists = fileManager.fileExists(atPath: fileURL.path)
    try damagedCopy().deleteWhenExpired()
    var openedDatabase: OpaquePointer?
    let openCode = sqlite3_open_v2(
      fileURL.path,
      &openedDatabase,
      SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX,
      nil
    )
    guard openCode == SQLITE_OK, let openedDatabase else {
      let message =
        openedDatabase.map { String(cString: sqlite3_errmsg($0)) }
        ?? "Could not open the database."
      if let openedDatabase { sqlite3_close_v2(openedDatabase) }
      throw NativeLocationJournalError.database(
        operation: "open",
        code: openCode,
        message: message
      )
    }

    database = openedDatabase
    do {
      sqlite3_extended_result_codes(openedDatabase, 1)
      let timeoutCode = sqlite3_busy_timeout(openedDatabase, busyTimeoutMs)
      guard timeoutCode == SQLITE_OK else {
        throw databaseError(operation: "configure busy timeout", code: timeoutCode)
      }

      try execute("PRAGMA page_size = \(Self.requestedPageSize)")
      // What is deleted is overwritten, so an erased route is gone from the file.
      try execute("PRAGMA secure_delete = ON")
      try execute("PRAGMA auto_vacuum = INCREMENTAL")
      try execute("PRAGMA journal_mode = TRUNCATE")
      try execute("PRAGMA synchronous = FULL")
      try execute("PRAGMA temp_store = MEMORY")
      let pageSize = try queryPragmaInt("page_size")
      guard pageSize > 0 else {
        throw NativeLocationJournalError.database(
          operation: "read page size",
          code: SQLITE_MISUSE,
          message: "SQLite returned an invalid page size."
        )
      }
      let maximumPageCount = max(
        1,
        maximumBytes / Int(pageSize)
      )
      try execute("PRAGMA max_page_count = \(maximumPageCount)")
      try execute(
        """
        CREATE TABLE IF NOT EXISTS pending_locations (
          sequence INTEGER PRIMARY KEY AUTOINCREMENT,
          event_id TEXT NOT NULL UNIQUE CHECK(length(event_id) > 0),
          track_id TEXT NOT NULL CHECK(length(track_id) > 0),
          captured_at_ms INTEGER NOT NULL,
          created_at_ms INTEGER NOT NULL,
          payload BLOB NOT NULL CHECK(length(payload) > 0)
        )
        """
      )
      try execute(
        """
        CREATE INDEX IF NOT EXISTS pending_locations_capture_order
        ON pending_locations(captured_at_ms, sequence)
        """
      )
      try execute(
        """
        CREATE TABLE IF NOT EXISTS capture_fix_counts (
          sequence INTEGER PRIMARY KEY AUTOINCREMENT,
          track_id TEXT NOT NULL,
          capture_generation_id TEXT NOT NULL,
          fix_count INTEGER NOT NULL,
          UNIQUE(track_id, capture_generation_id)
        )
        """
      )
      try execute(
        """
        CREATE TABLE IF NOT EXISTS unreadable_locations (
          sequence INTEGER PRIMARY KEY AUTOINCREMENT,
          event_id TEXT,
          track_id TEXT,
          payload BLOB,
          set_aside_at INTEGER NOT NULL
        )
        """
      )
      // 2 added the fix counts and the unreadable rows. Written only when it
      // changes: with a full disk no write succeeds, and the fixes in the
      // journal must still be readable.
      if try queryPragmaInt("user_version") != 2 {
        try execute("PRAGMA user_version = 2")
      }
      try verifyIntegrity()
      try? deleteExpiredUnreadableRows()
      pendingCount = try queryCount()
      try protect(fileURL, exists: exists)
      return pendingCount
    } catch {
      close()
      throw error
    }
  }

  private func deleteExpiredUnreadableRows() throws {
    let oldest = Date().addingTimeInterval(-DamagedDatabaseCopy.lifetime)
    try run(
      "DELETE FROM unreadable_locations WHERE set_aside_at < ?",
      operation: "delete expired unreadable rows"
    ) { sqlite3_bind_int64($0, 1, epochMilliseconds(oldest)) }
  }

  @discardableResult
  func ensureCapacityForCapture() throws -> Int {
    let count = try prepare()
    guard count < Self.maximumPendingEvents else {
      throw NativeLocationJournalError.capacity(
        current: count,
        maximum: Self.maximumPendingEvents
      )
    }
    return count
  }

  /// Commits the exact envelope before it is delivered over EventChannel.
  @discardableResult
  func append(_ event: [String: Any]) throws -> Int {
    guard let result = try appendAll([event]).first else {
      throw NativeLocationJournalError.invalidEvent("No event was appended.")
    }
    return try result.get()
  }

  /// Appends one Core Location callback's events in a single transaction.
  ///
  /// Each event gets its own result: an invalid event or a full journal fails
  /// only that event, and later events are still tried, as separate appends
  /// were. A SQLite failure rolls the whole batch back and is thrown.
  func appendAll(_ events: [[String: Any]]) throws -> [Result<Int, Error>] {
    try repairingDamage { try appendPrepared(events) }
  }

  private func appendPrepared(_ events: [[String: Any]]) throws -> [Result<Int, Error>] {
    try prepare()
    let encoded = events.map { event in Result { try encode(event) } }
    guard encoded.contains(where: { if case .success = $0 { return true } else { return false } })
    else {
      return encoded.map { $0.map { _ in pendingCount } }
    }
    return try appendEncoded(encoded)
  }

  private func appendEncoded(_ encoded: [Result<EncodedEvent, Error>]) throws -> [Result<Int, Error>] {
    return try transaction {
      let statement = try prepareStatement(Self.insertSQL, operation: "prepare insert")
      defer { sqlite3_finalize(statement) }
      var stored: [(generation: CaptureGeneration, count: Int)] = []
      let results = try encoded.map { item -> Result<Int, Error> in
        switch item {
        case .failure(let error):
          return .failure(error)
        case .success(let event):
          guard pendingCount < Self.maximumPendingEvents else {
            return .failure(
              NativeLocationJournalError.capacity(
                current: pendingCount,
                maximum: Self.maximumPendingEvents
              ))
          }
          // An ignored duplicate is stored already, and counted.
          if try insert(event, using: statement), let generation = event.generation {
            if stored.last?.generation == generation {
              stored[stored.count - 1].count += 1
            } else {
              stored.append((generation, 1))
            }
          }
          return .success(pendingCount)
        }
      }
      for (generation, count) in stored { try raiseFixCount(of: generation, by: count) }
      return results
    }
  }

  private func raiseFixCount(of generation: CaptureGeneration, by count: Int) throws {
    let raised = try run(
      """
      UPDATE capture_fix_counts SET fix_count = fix_count + ?
      WHERE track_id = ? AND capture_generation_id = ?
      """,
      operation: "raise fix count"
    ) { statement in
      sqlite3_bind_int64(statement, 1, Int64(count))
      try bind(generation.trackId, to: statement, index: 2, operation: "bind track ID")
      try bind(generation.id, to: statement, index: 3, operation: "bind generation")
    }
    guard raised == 0 else { return }
    try run(
      """
      INSERT INTO capture_fix_counts(track_id, capture_generation_id, fix_count)
      VALUES (?, ?, ?)
      """,
      operation: "insert fix count"
    ) { statement in
      try bind(generation.trackId, to: statement, index: 1, operation: "bind track ID")
      try bind(generation.id, to: statement, index: 2, operation: "bind generation")
      sqlite3_bind_int64(statement, 3, Int64(count))
    }
    try run(
      """
      DELETE FROM capture_fix_counts WHERE sequence NOT IN (
        SELECT sequence FROM capture_fix_counts ORDER BY sequence DESC LIMIT ?
      )
      """,
      operation: "limit fix counts"
    ) { sqlite3_bind_int64($0, 1, Int64(Self.maximumFixCountGenerations)) }
  }

  /// How many fixes of a route each capture generation has journaled, oldest
  /// first. Acknowledging a fix never lowers its count.
  func fixCounts(trackId: String) throws -> [[String: Any]] {
    try repairingDamage { try readFixCounts(trackId: trackId) }
  }

  private func readFixCounts(trackId: String) throws -> [[String: Any]] {
    try prepare()
    let statement = try prepareStatement(
      """
      SELECT capture_generation_id, fix_count FROM capture_fix_counts
      WHERE track_id = ? ORDER BY sequence
      """,
      operation: "prepare fix counts"
    )
    defer { sqlite3_finalize(statement) }
    try bind(trackId, to: statement, index: 1, operation: "bind track ID")
    var counts: [[String: Any]] = []
    while true {
      let stepCode = sqlite3_step(statement)
      if stepCode == SQLITE_DONE { return counts }
      guard stepCode == SQLITE_ROW, let generation = sqlite3_column_text(statement, 0) else {
        throw databaseError(operation: "read fix counts", code: stepCode)
      }
      counts.append([
        "captureGenerationId": String(cString: generation),
        "count": Int(sqlite3_column_int64(statement, 1)),
      ])
    }
  }

  private static let insertSQL =
    """
    INSERT OR IGNORE INTO pending_locations(
      event_id, track_id, captured_at_ms, created_at_ms, payload
    ) VALUES (?, ?, ?, ?, ?)
    """

  private struct CaptureGeneration: Equatable {
    let trackId: String
    let id: String
  }

  private struct EncodedEvent {
    let eventId: String
    let trackId: String
    let generation: CaptureGeneration?
    let capturedAtMs: Int64
    let payload: Data
  }

  /// JSON has no NaN and no infinity. An invalid number becomes null, as a
  /// value the phone doesn't know, so that one of them never costs the fix.
  static func withoutInvalidNumbers(_ event: [String: Any]) -> [String: Any] {
    JSONSerialization.isValidJSONObject(event)
      ? event : event.mapValues(withoutInvalidNumbers)
  }

  private static func withoutInvalidNumbers(_ value: Any) -> Any {
    if let map = value as? [String: Any] { return map.mapValues(withoutInvalidNumbers) }
    if let list = value as? [Any] { return list.map(withoutInvalidNumbers) }
    if let number = value as? NSNumber, !number.doubleValue.isFinite { return NSNull() }
    return value
  }

  private func encode(_ event: [String: Any]) throws -> EncodedEvent {
    guard let eventId = event["eventId"] as? String, !eventId.isEmpty else {
      throw NativeLocationJournalError.invalidEvent("eventId is required.")
    }
    guard let trackId = event["trackId"] as? String, !trackId.isEmpty else {
      throw NativeLocationJournalError.invalidEvent("trackId is required.")
    }
    let event = Self.withoutInvalidNumbers(event)
    guard let timestamp = event["timestamp"] as? NSNumber else {
      throw NativeLocationJournalError.invalidEvent("timestamp is required.")
    }
    guard JSONSerialization.isValidJSONObject(event) else {
      throw NativeLocationJournalError.invalidEvent("payload is not valid JSON.")
    }

    let payload: Data
    do {
      payload = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys])
    } catch {
      throw NativeLocationJournalError.invalidEvent(
        "payload could not be encoded (\(redactedErrorSummary(error)))."
      )
    }
    guard payload.count <= Self.maximumPayloadBytes else {
      throw NativeLocationJournalError.invalidEvent(
        "payload is \(payload.count) bytes; maximum is \(Self.maximumPayloadBytes)."
      )
    }
    return EncodedEvent(
      eventId: eventId,
      trackId: trackId,
      generation: (event["captureGenerationId"] as? String).map {
        CaptureGeneration(trackId: trackId, id: $0)
      },
      capturedAtMs: timestamp.int64Value,
      payload: payload
    )
  }

  /// Inserts [event] with a prepared insert, leaving it reset for reuse, and
  /// returns whether it is a new row.
  private func insert(_ event: EncodedEvent, using statement: OpaquePointer) throws -> Bool {
    defer {
      sqlite3_reset(statement)
      sqlite3_clear_bindings(statement)
    }
    try bind(event.eventId, to: statement, index: 1, operation: "bind event ID")
    try bind(event.trackId, to: statement, index: 2, operation: "bind track ID")
    sqlite3_bind_int64(statement, 3, event.capturedAtMs)
    sqlite3_bind_int64(statement, 4, epochMilliseconds(Date()))
    let bindPayloadCode = event.payload.withUnsafeBytes { bytes in
      sqlite3_bind_blob(
        statement,
        5,
        bytes.baseAddress,
        Int32(bytes.count),
        sqliteTransient
      )
    }
    guard bindPayloadCode == SQLITE_OK else {
      throw databaseError(operation: "bind payload", code: bindPayloadCode)
    }

    let stepCode = sqlite3_step(statement)
    guard stepCode == SQLITE_DONE else {
      throw databaseError(operation: "insert", code: stepCode)
    }
    guard sqlite3_changes(requiredDatabase()) > 0 else { return false }
    pendingCount += 1
    return true
  }

  func pendingLocations() throws -> [[String: Any]] {
    try repairingDamage { try readPending() }
  }

  private func readPending() throws -> [[String: Any]] {
    try prepare()
    var events: [[String: Any]] = []
    events.reserveCapacity(pendingCount)
    var unreadable: [Int64] = []
    do {
      let statement = try prepareStatement(
        """
        SELECT sequence, event_id, track_id, payload
        FROM pending_locations
        ORDER BY captured_at_ms ASC, sequence ASC
        """,
        operation: "prepare pending query"
      )
      defer { sqlite3_finalize(statement) }
      while true {
        let stepCode = sqlite3_step(statement)
        if stepCode == SQLITE_DONE { break }
        guard stepCode == SQLITE_ROW else {
          throw databaseError(operation: "read pending events", code: stepCode)
        }
        if let event = decodeEvent(from: statement) {
          events.append(event)
        } else {
          unreadable.append(sqlite3_column_int64(statement, 0))
        }
      }
    }
    try? setAside(unreadable)
    return events
  }

  func pendingLocationPage(
    cursor: String?,
    maxRecords: Int,
    maxEncodedBytes: Int
  ) throws -> NativeLocationJournalPage {
    try repairingDamage {
      try readPage(cursor: cursor, maxRecords: maxRecords, maxEncodedBytes: maxEncodedBytes)
    }
  }

  private func readPage(
    cursor: String?,
    maxRecords: Int,
    maxEncodedBytes: Int
  ) throws -> NativeLocationJournalPage {
    try prepare()
    let afterSequence: Int64
    if let cursor {
      guard let parsed = Int64(cursor), parsed >= 0 else {
        throw NativeLocationJournalError.invalidCursor
      }
      afterSequence = parsed
    } else {
      afterSequence = 0
    }
    let recordLimit = min(max(maxRecords, 1), Self.maximumPageRecords)
    let byteLimit = min(
      max(maxEncodedBytes, Self.maximumPayloadBytes),
      Self.maximumPageBytes
    )
    var window = PageWindow(readThrough: afterSequence)
    repeat {
      window = try readWindow(
        after: window.readThrough, recordLimit: recordLimit, byteLimit: byteLimit)
      // Rows left where they are would be read again by the next page.
      try? setAside(window.unreadable)
      // Unreadable rows alone say nothing about the rows behind them.
    } while window.events.isEmpty && !window.unreadable.isEmpty

    let lastSequence = window.events.isEmpty ? afterSequence : window.lastSequence
    let remaining = try queryCount(after: lastSequence)
    return NativeLocationJournalPage(
      events: window.events,
      nextCursor: window.events.isEmpty ? nil : String(lastSequence),
      // Without an event everything up to the end has been looked at.
      hasMore: !window.events.isEmpty && (window.hasMore || remaining > 0),
      encodedBytes: window.encodedBytes,
      remainingCount: remaining
    )
  }

  private struct PageWindow {
    var events: [[String: Any]] = []
    var encodedBytes = 0
    /// Of the last event.
    var lastSequence: Int64 = 0
    var hasMore = false
    var unreadable: [Int64] = []
    /// Of the last row looked at.
    var readThrough: Int64
  }

  private func readWindow(
    after sequence: Int64,
    recordLimit: Int,
    byteLimit: Int
  ) throws -> PageWindow {
    let statement = try prepareStatement(
      """
      SELECT sequence, event_id, track_id, payload
      FROM pending_locations
      WHERE sequence > ?
      ORDER BY sequence ASC
      LIMIT ?
      """,
      operation: "prepare pending page query"
    )
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_int64(statement, 1, sequence)
    sqlite3_bind_int64(statement, 2, Int64(recordLimit + 1))

    var window = PageWindow(readThrough: sequence)
    window.events.reserveCapacity(recordLimit)
    while true {
      let stepCode = sqlite3_step(statement)
      if stepCode == SQLITE_DONE { return window }
      guard stepCode == SQLITE_ROW else {
        throw databaseError(operation: "read pending event page", code: stepCode)
      }
      let rowSequence = sqlite3_column_int64(statement, 0)
      guard let event = decodeEvent(from: statement) else {
        window.unreadable.append(rowSequence)
        window.readThrough = rowSequence
        continue
      }
      let payloadLength = Int(sqlite3_column_bytes(statement, 3))
      if window.events.count >= recordLimit
        || (!window.events.isEmpty && window.encodedBytes + payloadLength > byteLimit)
      {
        window.hasMore = true
        return window
      }
      window.events.append(event)
      window.encodedBytes += payloadLength
      window.lastSequence = rowSequence
      window.readThrough = rowSequence
    }
  }

  /// Moves rows that no longer decode out of the queue. One of them used to
  /// fail every read, and with it every opening of the app.
  private func setAside(_ sequences: [Int64]) throws {
    guard !sequences.isEmpty else { return }
    let now = epochMilliseconds(Date())
    try transaction {
      for sequence in sequences {
        try run(
          """
          INSERT INTO unreadable_locations(event_id, track_id, payload, set_aside_at)
          SELECT event_id, track_id, payload, ? FROM pending_locations WHERE sequence = ?
          """,
          operation: "set an unreadable row aside"
        ) { statement in
          sqlite3_bind_int64(statement, 1, now)
          sqlite3_bind_int64(statement, 2, sequence)
        }
        pendingCount -= try run(
          "DELETE FROM pending_locations WHERE sequence = ?",
          operation: "remove an unreadable row"
        ) { sqlite3_bind_int64($0, 1, sequence) }
      }
    }
  }

  func acknowledge(eventIds: [String]) throws -> NativeLocationJournalAcknowledgement {
    try repairingDamage { try deleteAcknowledged(eventIds) }
  }

  private func deleteAcknowledged(
    _ eventIds: [String]
  ) throws -> NativeLocationJournalAcknowledgement {
    try prepare()
    let uniqueEventIds = Array(Set(eventIds))
    guard uniqueEventIds.allSatisfy({ !$0.isEmpty }) else {
      throw NativeLocationJournalError.invalidEvent(
        "acknowledgement event IDs must be non-empty."
      )
    }
    guard !uniqueEventIds.isEmpty else {
      return NativeLocationJournalAcknowledgement(deleted: 0, remaining: pendingCount)
    }

    return try transaction {
      let statement = try prepareStatement(
        "DELETE FROM pending_locations WHERE event_id = ?",
        operation: "prepare acknowledgement"
      )
      defer { sqlite3_finalize(statement) }

      var deleted = 0
      for eventId in uniqueEventIds {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        try bind(eventId, to: statement, index: 1, operation: "bind acknowledgement")
        let stepCode = sqlite3_step(statement)
        guard stepCode == SQLITE_DONE else {
          throw databaseError(operation: "acknowledge", code: stepCode)
        }
        deleted += Int(sqlite3_changes(requiredDatabase()))
      }
      pendingCount = max(0, pendingCount - deleted)
      return NativeLocationJournalAcknowledgement(
        deleted: deleted,
        remaining: pendingCount
      )
    }
  }

  func deleteTrack(trackId: String) throws -> Int {
    let deleted = try repairingDamage { try deleteRows(trackId: trackId) }
    // A damaged copy may still hold fixes of this route.
    try? damagedCopy().delete()
    return deleted
  }

  private func deleteRows(trackId: String) throws -> Int {
    try prepare()
    guard !trackId.isEmpty, trackId.utf8.count <= 512 else {
      throw NativeLocationJournalError.invalidEvent("A valid trackId is required.")
    }
    return try transaction {
      func delete(from table: String) throws -> Int {
        try run("DELETE FROM \(table) WHERE track_id = ?", operation: "delete track rows") {
          try bind(trackId, to: $0, index: 1, operation: "bind track deletion")
        }
      }
      _ = try delete(from: "capture_fix_counts")
      _ = try delete(from: "unreadable_locations")
      let deleted = try delete(from: "pending_locations")
      pendingCount = max(0, pendingCount - deleted)
      return deleted
    }
  }

  func diagnostic(performMaintenance: Bool = false) throws -> [String: Any] {
    try prepare()
    let integrity = try quickCheck()
    let pageSize = try queryPragmaInt("page_size")
    let pageCount = try queryPragmaInt("page_count")
    let freelistPages = min(
      max(try queryPragmaInt("freelist_count"), 0),
      max(pageCount, 0)
    )
    let livePages = max(pageCount - freelistPages, 0)
    let pendingPayloadBytes = try queryPendingPayloadBytes()
    return [
      "damagedJournalSetAsideAt": (try? damagedCopy())?.date().map(epochMilliseconds) ?? NSNull(),
      "platform": "ios",
      "healthy": integrity == "ok",
      "opened": true,
      "databaseName": Self.databaseName,
      "integrityCheck": integrity,
      "stats": [
        "pendingRows": pendingCount,
        "unreadableRows": try queryCount(of: "unreadable_locations"),
        "pendingPayloadBytes": pendingPayloadBytes,
        "pageSizeBytes": pageSize,
        "pageCount": pageCount,
        "freelistPages": freelistPages,
        "livePages": livePages,
        "liveDatabaseBytes": livePages * pageSize,
        "maxPageCount": try queryPragmaInt("max_page_count"),
        "maintenanceResult": performMaintenance ? "not_required" : "not_run",
      ],
    ]
  }

  private func journalFileURL() throws -> URL {
    guard
      let applicationSupport = baseDirectory
        ?? fileManager.urls(
          for: .applicationSupportDirectory,
          in: .userDomainMask
        ).first
    else {
      throw NativeLocationJournalError.fileSystem(
        "Application Support directory is unavailable."
      )
    }

    let directory = applicationSupport.appendingPathComponent(
      Self.directoryName,
      isDirectory: true
    )
    let exists = fileManager.fileExists(atPath: directory.path)
    do {
      try fileManager.createDirectory(
        at: directory,
        withIntermediateDirectories: true,
        attributes: [
          .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
      )
    } catch {
      throw NativeLocationJournalError.fileSystem(
        "the journal directory could not be prepared (\(redactedErrorSummary(error)))."
      )
    }
    try protect(directory, exists: exists)
    return directory.appendingPathComponent(Self.databaseName, isDirectory: false)
  }

  /// Keeps `url` readable after the first unlock only, and out of backups.
  ///
  /// Something that exists has been protected before. Doing it again may fail
  /// on a full disk, and the fixes in the journal must still be readable.
  private func protect(_ url: URL, exists: Bool) throws {
    do {
      try fileManager.setAttributes(
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
        ofItemAtPath: url.path
      )
      var protectedURL = url
      var resourceValues = URLResourceValues()
      resourceValues.isExcludedFromBackup = true
      try protectedURL.setResourceValues(resourceValues)
    } catch {
      guard exists else {
        throw NativeLocationJournalError.fileSystem(
          "journal file protection could not be applied (\(redactedErrorSummary(error)))."
        )
      }
    }
  }

  private func verifyIntegrity() throws {
    let result = try quickCheck()
    guard result == "ok" else {
      throw NativeLocationJournalError.corruptEvent("SQLite quick check returned: \(result)")
    }
  }

  private func quickCheck() throws -> String {
    let statement = try prepareStatement(
      "PRAGMA quick_check(1)",
      operation: "prepare quick check"
    )
    defer { sqlite3_finalize(statement) }
    let stepCode = sqlite3_step(statement)
    guard stepCode == SQLITE_ROW, let resultText = sqlite3_column_text(statement, 0) else {
      throw databaseError(operation: "quick check", code: stepCode)
    }
    return String(cString: resultText)
  }

  private func queryCount(of table: String = "pending_locations") throws -> Int {
    let statement = try prepareStatement(
      "SELECT COUNT(*) FROM \(table)",
      operation: "prepare count"
    )
    defer { sqlite3_finalize(statement) }
    let stepCode = sqlite3_step(statement)
    guard stepCode == SQLITE_ROW else {
      throw databaseError(operation: "count", code: stepCode)
    }
    return Int(sqlite3_column_int64(statement, 0))
  }

  private func queryPendingPayloadBytes() throws -> Int64 {
    let statement = try prepareStatement(
      "SELECT COALESCE(SUM(length(payload)), 0) FROM pending_locations",
      operation: "prepare pending payload bytes"
    )
    defer { sqlite3_finalize(statement) }
    let stepCode = sqlite3_step(statement)
    guard stepCode == SQLITE_ROW else {
      throw databaseError(operation: "read pending payload bytes", code: stepCode)
    }
    return sqlite3_column_int64(statement, 0)
  }

  private func queryPragmaInt(_ name: String) throws -> Int64 {
    let statement = try prepareStatement(
      "PRAGMA \(name)",
      operation: "prepare \(name) pragma"
    )
    defer { sqlite3_finalize(statement) }
    let stepCode = sqlite3_step(statement)
    guard stepCode == SQLITE_ROW else {
      throw databaseError(operation: "read \(name) pragma", code: stepCode)
    }
    return sqlite3_column_int64(statement, 0)
  }

  private func queryCount(after sequence: Int64) throws -> Int {
    let statement = try prepareStatement(
      "SELECT COUNT(*) FROM pending_locations WHERE sequence > ?",
      operation: "prepare count after sequence"
    )
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_int64(statement, 1, sequence)
    let stepCode = sqlite3_step(statement)
    guard stepCode == SQLITE_ROW else {
      throw databaseError(operation: "count after sequence", code: stepCode)
    }
    return Int(sqlite3_column_int64(statement, 0))
  }

  /// The event of a row with the columns sequence, event_id, track_id and
  /// payload, or nil when its payload can no longer be read.
  private func decodeEvent(from statement: OpaquePointer) -> [String: Any]? {
    guard let eventIdText = sqlite3_column_text(statement, 1),
      let trackIdText = sqlite3_column_text(statement, 2),
      let payloadBytes = sqlite3_column_blob(statement, 3)
    else { return nil }
    let payloadLength = Int(sqlite3_column_bytes(statement, 3))
    guard payloadLength > 0, payloadLength <= Self.maximumPayloadBytes else { return nil }
    let payload = Data(bytes: payloadBytes, count: payloadLength)
    guard let event = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
      event["eventId"] as? String == String(cString: eventIdText),
      event["trackId"] as? String == String(cString: trackIdText)
    else { return nil }
    return event
  }

  private func transaction<T>(_ body: () throws -> T) throws -> T {
    let countBefore = pendingCount
    try execute("BEGIN IMMEDIATE")
    do {
      let value = try body()
      try execute("COMMIT")
      return value
    } catch {
      try? execute("ROLLBACK")
      pendingCount = countBefore
      throw error
    }
  }

  private func execute(_ sql: String) throws {
    let database = try requiredDatabaseOrThrow()
    var errorMessage: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(database, sql, nil, nil, &errorMessage)
    guard code == SQLITE_OK else {
      let message =
        errorMessage.map { String(cString: $0) }
        ?? String(cString: sqlite3_errmsg(database))
      if let errorMessage { sqlite3_free(errorMessage) }
      throw databaseError(operation: "execute SQL", code: code, message: message)
    }
  }

  /// Runs one statement that returns no rows; the result is how many rows it
  /// changed.
  @discardableResult
  private func run(
    _ sql: String,
    operation: String,
    bind: (OpaquePointer) throws -> Void
  ) throws -> Int {
    let statement = try prepareStatement(sql, operation: operation)
    defer { sqlite3_finalize(statement) }
    try bind(statement)
    let stepCode = sqlite3_step(statement)
    guard stepCode == SQLITE_DONE else {
      throw databaseError(operation: operation, code: stepCode)
    }
    return Int(sqlite3_changes(requiredDatabase()))
  }

  private func prepareStatement(_ sql: String, operation: String) throws -> OpaquePointer {
    let database = try requiredDatabaseOrThrow()
    var statement: OpaquePointer?
    let code = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
    guard code == SQLITE_OK, let statement else {
      throw databaseError(operation: operation, code: code)
    }
    return statement
  }

  private func bind(
    _ value: String,
    to statement: OpaquePointer,
    index: Int32,
    operation: String
  ) throws {
    let code = sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
    guard code == SQLITE_OK else {
      throw databaseError(operation: operation, code: code)
    }
  }

  private func requiredDatabase() -> OpaquePointer {
    // All callers have successfully completed prepare(). Keeping this helper
    // non-optional makes sqlite3_changes calls readable without force unwraps.
    database!
  }

  private func requiredDatabaseOrThrow() throws -> OpaquePointer {
    guard let database else {
      throw NativeLocationJournalError.database(
        operation: "access",
        code: SQLITE_MISUSE,
        message: "Database has not been opened."
      )
    }
    return database
  }

  private func databaseError(
    operation: String,
    code: Int32,
    message: String? = nil
  ) -> NativeLocationJournalError {
    let text =
      message ?? database.map { String(cString: sqlite3_errmsg($0)) }
      ?? "Database is unavailable."
    let error = NativeLocationJournalError.database(
      operation: operation, code: code, message: text)
    guard
      Self.meansNoSpace(code: code, systemError: database.map(sqlite3_system_errno) ?? 0)
    else { return error }
    return isAtOwnLimit
      ? .capacity(current: pendingCount, maximum: Self.maximumPendingEvents) : .storageFull
  }

  /// Whether the file has reached `max_page_count`, give or take the pages of
  /// the row that no longer fitted. Never throws: it explains another error.
  private var isAtOwnLimit: Bool {
    func pragma(_ name: String) -> Int64? {
      var statement: OpaquePointer?
      defer { sqlite3_finalize(statement) }
      guard sqlite3_prepare_v2(database, "PRAGMA \(name)", -1, &statement, nil) == SQLITE_OK,
        sqlite3_step(statement) == SQLITE_ROW
      else { return nil }
      return sqlite3_column_int64(statement, 0)
    }
    let rowPages = Int64(Self.maximumPayloadBytes / Self.requestedPageSize) * 2
    guard let pages = pragma("page_count"), let limit = pragma("max_page_count") else {
      return false
    }
    return pages + rowPages >= limit
  }

  /// SQLite reports a full disk as such only while it writes the file itself.
  static func meansNoSpace(code: Int32, systemError: Int32) -> Bool {
    switch code & 0xFF {
    case SQLITE_FULL: return true
    case SQLITE_IOERR, SQLITE_CANTOPEN: return systemError == ENOSPC
    default: return false
    }
  }

  private func epochMilliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1_000).rounded())
  }
}
