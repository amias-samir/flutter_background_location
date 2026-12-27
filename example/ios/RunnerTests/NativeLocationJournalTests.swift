import SQLite3
import XCTest

@testable import flutter_background_location_tracker

/// The journal lives in the host app's container, so each test scopes its rows
/// to a unique track and deletes them afterwards.
final class NativeLocationJournalTests: XCTestCase {
  private var journal: NativeLocationJournal!
  private var trackId = ""

  override func setUpWithError() throws {
    journal = NativeLocationJournal()
    _ = try journal.prepare()
    trackId = "journal-test-\(UUID().uuidString)"
  }

  override func tearDownWithError() throws {
    _ = try journal.deleteTrack(trackId: trackId)
  }

  private func event(_ index: Int) -> [String: Any] {
    [
      "eventId": "\(trackId)-\(index)",
      "trackId": trackId,
      "timestamp": NSNumber(value: Int64(1_784_534_400_000 + index * 1_000)),
      "lat": 0.001,
      "lon": 0.001 + Double(index) / 100_000,
      "motionEvidence": ["state": "moving", "confidence": 70],
    ]
  }

  func testAppendAllStoresACallbackInOrderAndReportsEachEvent() throws {
    let before = try journal.prepare()

    let results = try journal.appendAll([event(1), event(2), event(3)])

    XCTAssertEqual(results.count, 3)
    XCTAssertEqual(try results.map { try $0.get() }, [before + 1, before + 2, before + 3])
    let stored = try journal.pendingLocations()
      .filter { $0["trackId"] as? String == trackId }
    XCTAssertEqual(stored.compactMap { $0["eventId"] as? String }, [
      "\(trackId)-1", "\(trackId)-2", "\(trackId)-3",
    ])
    XCTAssertEqual(
      (stored.first?["motionEvidence"] as? [String: Any])?["state"] as? String,
      "moving"
    )
  }

  func testDuplicatesAndInvalidEventsFailOnlyThemselves() throws {
    _ = try journal.appendAll([event(1)])
    let before = try journal.prepare()
    var invalid = event(9)
    invalid["eventId"] = ""

    let results = try journal.appendAll([event(1), invalid, event(2)])

    // A duplicate identity is already durable: success without a new row.
    XCTAssertEqual(try results[0].get(), before)
    XCTAssertThrowsError(try results[1].get())
    XCTAssertEqual(try results[2].get(), before + 1)
  }

  func testSingleAppendMatchesTheBatchPath() throws {
    let before = try journal.prepare()

    XCTAssertEqual(try journal.append(event(1)), before + 1)
    XCTAssertEqual(try journal.append(event(1)), before + 1)
  }
}

/// A journal SQLite can no longer read, each in its own directory.
final class DamagedLocationJournalTests: XCTestCase {
  private var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("fbl-damaged-\(UUID().uuidString)", isDirectory: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: directory)
  }

  private var file: URL {
    directory.appendingPathComponent("flutter_background_location/pending_locations.sqlite3")
  }
  private var damaged: URL { file.appendingPathExtension("damaged") }

  private func event(_ index: Int) -> [String: Any] {
    [
      "eventId": "event-\(index)",
      "trackId": "route",
      "timestamp": NSNumber(value: Int64(1_784_534_400_000 + index * 1_000)),
      "lat": 0.001,
      "lon": 0.001,
      "padding": String(repeating: "x", count: 600),
    ]
  }

  private func fill(_ count: Int) throws {
    let journal = NativeLocationJournal(baseDirectory: directory)
    _ = try journal.appendAll((1...count).map(event))
  }

  func testAFileThatIsNoDatabaseIsSetAsideAndRecordingContinues() throws {
    try fill(3)
    try Data(repeating: 0x5A, count: 8_192).write(to: file)

    let journal = NativeLocationJournal(baseDirectory: directory)
    XCTAssertEqual(try journal.prepare(), 0)
    XCTAssertEqual(try journal.append(event(9)), 1)
    XCTAssertTrue(FileManager.default.fileExists(atPath: damaged.path))
    XCTAssertFalse(try journal.diagnostic()["damagedJournalSetAsideAt"] is NSNull)

    // Reopening finds a healthy journal, not the damage again.
    let reopened = NativeLocationJournal(baseDirectory: directory)
    XCTAssertEqual(try reopened.prepare(), 1)
  }

  func testReadableFixesMoveToTheNewJournal() throws {
    try fill(60)
    // Destroy the last page of the file, well behind the first rows.
    let size = try XCTUnwrap(
      FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
    ).uint64Value
    let handle = try FileHandle(forWritingTo: file)
    handle.seek(toFileOffset: size - 4_096)
    handle.write(Data(repeating: 0xFF, count: 4_096))
    handle.closeFile()

    let journal = NativeLocationJournal(baseDirectory: directory)
    let kept = try journal.pendingLocationPage(
      cursor: nil, maxRecords: 250, maxEncodedBytes: 900 * 1_024)
    XCTAssertGreaterThan(kept.events.count, 20)
    XCTAssertEqual(kept.events.first?["eventId"] as? String, "event-1")
    XCTAssertTrue(FileManager.default.fileExists(atPath: damaged.path))
  }

  func testFixesBehindADamagedPageAreKeptToo() throws {
    try fill(200)
    var bytes = try Data(contentsOf: file)
    let page = 4_096
    // The table page with fix 100; an index page has no padding.
    let ruined = try XCTUnwrap(
      stride(from: page, to: bytes.count, by: page).first { start in
        let part = bytes[start..<start + page]
        return part.range(of: Data("event-100".utf8)) != nil
          && part.range(of: Data(repeating: 0x78, count: 300)) != nil
      })
    bytes.replaceSubrange(ruined..<ruined + page, with: Data(repeating: 0xA5, count: page))
    try bytes.write(to: file)

    let journal = NativeLocationJournal(baseDirectory: directory)
    let kept = try journal.pendingLocationPage(
      cursor: nil, maxRecords: 250, maxEncodedBytes: 900 * 1_024)
    let ids = kept.events.compactMap { $0["eventId"] as? String }
    XCTAssertGreaterThan(ids.count, 185)
    XCTAssertLessThan(ids.count, 200)
    XCTAssertEqual(ids.first, "event-1")
    XCTAssertEqual(ids.last, "event-200")
  }

  func testATableThatCannotBeReadAtAllGivesUpSoon() {
    struct Unreadable: Error {}
    var reads = 0
    DamagedTableReader.readAround(1...(Int64(1) << 40)) { _ in
      reads += 1
      throw Unreadable()
    }
    XCTAssertLessThanOrEqual(reads, 2_000)
  }

  func testTheDamagedCopyIsKeptForThirtyDays() throws {
    try fill(3)
    try Data(repeating: 0x5A, count: 8_192).write(to: file)
    _ = try NativeLocationJournal(baseDirectory: directory).prepare()
    let note = file.appendingPathExtension("damaged.set-aside")
    func setAside(daysAgo days: Double) throws {
      let time = Date().addingTimeInterval(-days * 24 * 60 * 60).timeIntervalSince1970
      try Data(String(time).utf8).write(to: note)
    }

    try setAside(daysAgo: 29)
    _ = try NativeLocationJournal(baseDirectory: directory).prepare()
    XCTAssertTrue(FileManager.default.fileExists(atPath: damaged.path))

    try setAside(daysAgo: 31)
    _ = try NativeLocationJournal(baseDirectory: directory).prepare()
    XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: note.path))
  }

  func testDeletingARouteDeletesTheDamagedCopy() throws {
    try fill(3)
    try Data(repeating: 0x5A, count: 8_192).write(to: file)
    let journal = NativeLocationJournal(baseDirectory: directory)
    _ = try journal.prepare()

    _ = try journal.deleteTrack(trackId: "route")

    XCTAssertFalse(FileManager.default.fileExists(atPath: damaged.path))
  }
}

/// Fixes nobody loses: errors that pass, rows that no longer decode, and the
/// counts that show it. Each test has its own directory.
final class JournalReliabilityTests: XCTestCase {
  private var directory: URL!
  private lazy var journal = NativeLocationJournal(baseDirectory: directory, busyTimeoutMs: 0)

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("fbl-journal-\(UUID().uuidString)", isDirectory: true)
  }

  override func tearDownWithError() throws {
    journal.close()
    try? FileManager.default.removeItem(at: directory)
  }

  private var file: URL {
    directory.appendingPathComponent("flutter_background_location/pending_locations.sqlite3")
  }

  private func event(
    _ index: Int,
    trackId: String = "route",
    generation: String? = "generation-1"
  ) -> [String: Any] {
    var event: [String: Any] = [
      "eventId": "\(trackId)-\(index)",
      "trackId": trackId,
      "timestamp": NSNumber(value: Int64(1_784_534_400_000 + index * 1_000)),
      "lat": 0.001,
    ]
    event["captureGenerationId"] = generation
    return event
  }

  private func ids(_ events: [[String: Any]]) -> [String] {
    events.compactMap { $0["eventId"] as? String }
  }

  private func page() throws -> NativeLocationJournalPage {
    try journal.pendingLocationPage(cursor: nil, maxRecords: 100, maxEncodedBytes: 900 * 1_024)
  }

  private func counts(_ trackId: String = "route") throws -> [String: Int] {
    let counts = try journal.fixCounts(trackId: trackId).map {
      ($0["captureGenerationId"] as? String ?? "", $0["count"] as? Int ?? 0)
    }
    return Dictionary(uniqueKeysWithValues: counts)
  }

  /// Runs `operation` on the queue and returns its result and the waits.
  private func run<T>(
    onWait: @escaping (TimeInterval) -> Void = { _ in },
    _ operation: (NativeLocationJournalQueue, @escaping (Result<T, Error>) -> Void) -> Void
  ) throws -> (result: Result<T, Error>, waits: [TimeInterval]) {
    var waits: [TimeInterval] = []
    let queue = NativeLocationJournalQueue(
      journal: journal,
      wait: {
        waits.append($0)
        onWait($0)
      })
    let answered = expectation(description: "answered")
    var result: Result<T, Error>?
    operation(queue) {
      result = $0
      answered.fulfill()
    }
    wait(for: [answered], timeout: 10)
    return (try XCTUnwrap(result), waits)
  }

  // MARK: - Errors that pass

  func testAPassingErrorLosesNoFix() throws {
    _ = try journal.appendAll([event(1)])
    let other = try TestDatabase(file)
    try other.run("BEGIN EXCLUSIVE")

    let stored: (result: Result<[Result<Int, Error>], Error>, waits: [TimeInterval]) = try run(
      onWait: { if $0 == 1 { try? other.run("COMMIT") } },
      { $0.appendAll([self.event(2), self.event(3)], completion: $1) })

    XCTAssertEqual(try stored.result.get().map { try $0.get() }, [2, 3])
    XCTAssertEqual(stored.waits, [0.1, 1])
    XCTAssertEqual(ids(try journal.pendingLocations()), ["route-1", "route-2", "route-3"])
    XCTAssertEqual(try counts(), ["generation-1": 3])
  }

  func testAnErrorThatStaysIsReportedAfterThreeMoreTries() throws {
    _ = try journal.prepare()
    let other = try TestDatabase(file)
    try other.run("BEGIN EXCLUSIVE")

    let stored: (result: Result<[Result<Int, Error>], Error>, waits: [TimeInterval]) = try run {
      $0.appendAll([self.event(1)], completion: $1)
    }

    XCTAssertThrowsError(try stored.result.get())
    XCTAssertEqual(stored.waits, [0.1, 1, 3])
    // And nothing is stuck afterwards.
    try other.run("COMMIT")
    XCTAssertEqual(try journal.append(event(1)), 1)
  }

  func testReadsAndAcknowledgementsAreNotRepeated() throws {
    _ = try journal.append(event(1))
    let other = try TestDatabase(file)
    try other.run("BEGIN EXCLUSIVE")

    let read: (result: Result<NativeLocationJournalPage, Error>, waits: [TimeInterval]) = try run {
      $0.pendingLocationPage(
        cursor: nil, maxRecords: 10, maxEncodedBytes: 100_000, completion: $1)
    }
    XCTAssertThrowsError(try read.result.get())
    XCTAssertEqual(read.waits, [])

    let acknowledged:
      (result: Result<NativeLocationJournalAcknowledgement, Error>, waits: [TimeInterval]) =
        try run { $0.acknowledge(eventIds: ["route-1"], completion: $1) }
    XCTAssertThrowsError(try acknowledged.result.get())
    XCTAssertEqual(acknowledged.waits, [])
    try other.run("COMMIT")
    XCTAssertEqual(try page().events.count, 1)
  }

  /// On a full disk not even the attributes of a file can be written.
  func testAFullDiskLeavesTheWaitingFixesReadable() throws {
    final class FullDisk: FileManager {
      override func setAttributes(
        _ attributes: [FileAttributeKey: Any], ofItemAtPath path: String
      ) throws {
        throw CocoaError(.fileWriteOutOfSpace)
      }
    }
    _ = try journal.append(event(1))

    journal = NativeLocationJournal(
      fileManager: FullDisk(), baseDirectory: directory, busyTimeoutMs: 0)
    XCTAssertEqual(try journal.prepare(), 1)
    XCTAssertEqual(ids(try page().events), ["route-1"])

    // A new one that cannot be protected holds no fixes.
    let other = directory.appendingPathComponent("other", isDirectory: true)
    XCTAssertThrowsError(
      try NativeLocationJournal(fileManager: FullDisk(), baseDirectory: other).prepare())
  }

  func testTheJournalsOwnLimitIsNotAFullDisk() throws {
    journal = NativeLocationJournal(
      baseDirectory: directory, maximumBytes: 400 * 1_024, busyTimeoutMs: 0)
    var large = event(0)
    large["padding"] = String(repeating: "x", count: 50_000)
    var failure: Error?
    for index in 1...20 where failure == nil {
      large["eventId"] = "route-\(index)"
      do { _ = try journal.append(large) } catch { failure = error }
    }
    guard case .capacity? = failure as? NativeLocationJournalError else {
      return XCTFail("\(String(describing: failure))")
    }
    // What is stored stays readable.
    XCTAssertGreaterThan(try page().events.count, 3)
  }

  func testAFullDiskIsRecognized() {
    func full(_ code: Int32, _ systemError: Int32 = 0) -> Bool {
      NativeLocationJournal.meansNoSpace(code: code, systemError: systemError)
    }
    XCTAssertTrue(full(SQLITE_FULL))
    XCTAssertTrue(full(SQLITE_IOERR | (3 << 8), ENOSPC))
    XCTAssertTrue(full(SQLITE_CANTOPEN, ENOSPC))
    XCTAssertFalse(full(SQLITE_IOERR | (3 << 8), EIO))
    XCTAssertFalse(full(SQLITE_BUSY, ENOSPC))
  }

  // MARK: - Invalid numbers and unreadable rows

  func testInvalidNumbersBecomeUnknownValues() throws {
    var strange = event(1)
    strange["altitude"] = Double.nan
    strange["motionEvidence"] = ["confidence": Double.infinity, "state": "moving"]
    strange["activityReadings"] = [["confidence": -Double.infinity], ["confidence": 50]]

    XCTAssertEqual(try journal.append(strange), 1)

    let stored = try XCTUnwrap(try journal.pendingLocations().first)
    XCTAssertTrue(stored["altitude"] is NSNull)
    let evidence = stored["motionEvidence"] as? [String: Any]
    XCTAssertTrue(evidence?["confidence"] is NSNull)
    XCTAssertEqual(evidence?["state"] as? String, "moving")
    let readings = stored["activityReadings"] as? [[String: Any]]
    XCTAssertTrue(readings?.first?["confidence"] is NSNull)
    XCTAssertEqual(readings?.last?["confidence"] as? Int, 50)
    XCTAssertEqual(stored["lat"] as? Double, 0.001)
  }

  private func ruin(_ eventIds: [String]) throws {
    let other = try TestDatabase(file)
    for id in eventIds {
      try other.run("UPDATE pending_locations SET payload = x'7B' WHERE event_id = '\(id)'")
    }
  }

  private func unreadableRows() throws -> Int? {
    (try journal.diagnostic()["stats"] as? [String: Any])?["unreadableRows"] as? Int
  }

  func testAnUnreadableRowNeverFailsAPage() throws {
    _ = try journal.appendAll((1...5).map { event($0) })
    try ruin(["route-2", "route-5"])

    let page = try page()

    XCTAssertEqual(ids(page.events), ["route-1", "route-3", "route-4"])
    XCTAssertFalse(page.hasMore)
    XCTAssertEqual(page.remainingCount, 0)
    XCTAssertEqual(try unreadableRows(), 2)
    // They no longer wait for an acknowledgement that cannot come.
    XCTAssertEqual(try journal.prepare(), 3)
    XCTAssertEqual(
      try TestDatabase(file).value("SELECT track_id FROM unreadable_locations"), "route")

    // Counted all the same: this is how Dart notices that fixes are missing.
    XCTAssertEqual(try counts(), ["generation-1": 5])
  }

  func testAPageOfUnreadableRowsLeadsToTheNextReadableOne() throws {
    _ = try journal.appendAll((1...8).map { event($0) })
    try ruin((1...7).map { "route-\($0)" })
    let page = try journal.pendingLocationPage(
      cursor: nil, maxRecords: 2, maxEncodedBytes: 900 * 1_024)
    XCTAssertEqual(ids(page.events), ["route-8"])
    XCTAssertFalse(page.hasMore)
    XCTAssertEqual(try unreadableRows(), 7)
  }

  func testNothingOfADeletedRouteStaysInTheFiles() throws {
    for index in 0..<300 { _ = try journal.append(event(index, trackId: "erased-route")) }
    _ = try journal.append(event(301, trackId: "other-route"))
    func traces() throws -> [String] {
      try FileManager.default.contentsOfDirectory(
        at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil
      ).filter { try Data(contentsOf: $0).range(of: Data("erased-route".utf8)) != nil }
        .map(\.lastPathComponent)
    }
    XCTAssertFalse(try traces().isEmpty)

    XCTAssertEqual(try journal.deleteTrack(trackId: "erased-route"), 300)

    XCTAssertEqual(try traces(), [])
    XCTAssertEqual(try journal.pendingLocations().count, 1)
  }

  func testUnreadableRowsGoWithTheirRouteAndAfterThirtyDays() throws {
    _ = try journal.appendAll([event(1), event(1, trackId: "other"), event(2, trackId: "other")])
    try ruin(["route-1", "other-1"])
    _ = try page()
    XCTAssertEqual(try unreadableRows(), 2)

    _ = try journal.deleteTrack(trackId: "route")
    XCTAssertEqual(try unreadableRows(), 1)

    let other = try TestDatabase(file)
    func age(days: Double) throws {
      let time = Date().addingTimeInterval(-days * 24 * 60 * 60).timeIntervalSince1970
      try other.run("UPDATE unreadable_locations SET set_aside_at = \(Int64(time * 1_000))")
      journal.close()
    }
    try age(days: 29)
    XCTAssertEqual(try unreadableRows(), 1)
    try age(days: 31)
    XCTAssertEqual(try unreadableRows(), 0)
    XCTAssertEqual(ids(try page().events), ["other-2"])
  }

  // MARK: - Fix counts

  func testCountsRiseOnlyWithNewRowsAndNeverFall() throws {
    _ = try journal.appendAll([event(1), event(2), event(3, generation: "generation-2")])
    _ = try journal.appendAll([event(2), event(4, generation: "generation-2")])
    _ = try journal.append(event(5, generation: nil))
    _ = try journal.append(event(1, trackId: "other"))
    XCTAssertEqual(try counts(), ["generation-1": 2, "generation-2": 2])

    _ = try journal.acknowledge(eventIds: ["route-1", "route-2", "route-3"])
    XCTAssertEqual(try counts(), ["generation-1": 2, "generation-2": 2])
    XCTAssertEqual(
      try journal.fixCounts(trackId: "route").compactMap { $0["captureGenerationId"] as? String },
      ["generation-1", "generation-2"])

    _ = try journal.deleteTrack(trackId: "route")
    XCTAssertEqual(try counts(), [:])
    XCTAssertEqual(try counts("other"), ["generation-1": 1])
  }

  func testOnlyTheNewestGenerationsAreKept() throws {
    let limit = NativeLocationJournal.maximumFixCountGenerations
    _ = try journal.appendAll((1...limit).map { event($0, generation: "generation-\($0)") })
    XCTAssertEqual(try counts().count, limit)
    _ = try journal.append(event(limit + 1, generation: "newest"))
    let kept = try counts()
    XCTAssertEqual(kept.count, limit)
    XCTAssertNil(kept["generation-1"])
    XCTAssertEqual(kept["newest"], 1)
  }

  func testARepairedJournalKeepsItsCounts() throws {
    var padded = (1...60).map { event($0) }
    for index in padded.indices {
      padded[index]["padding"] = String(repeating: "x", count: 600)
    }
    _ = try journal.appendAll(padded)
    journal.close()
    let size = try XCTUnwrap(
      FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber
    ).uint64Value
    let handle = try FileHandle(forWritingTo: file)
    handle.seek(toFileOffset: size - 4_096)
    handle.write(Data(repeating: 0xFF, count: 4_096))
    handle.closeFile()

    XCTAssertLessThan(try page().events.count, 60)
    XCTAssertEqual(try counts(), ["generation-1": 60])
  }

  /// A journal written by an earlier version, with fixes in it.
  func testAnOlderJournalGainsTheNewTables() throws {
    _ = try journal.appendAll([event(1), event(2)])
    journal.close()
    let older = try TestDatabase(file)
    try older.run("DROP TABLE capture_fix_counts")
    try older.run("DROP TABLE unreadable_locations")
    try older.run("PRAGMA user_version = 1")
    older.close()

    XCTAssertEqual(ids(try page().events), ["route-1", "route-2"])
    // No row is no alarm.
    XCTAssertEqual(try counts(), [:])
    _ = try journal.append(event(3))
    XCTAssertEqual(try counts(), ["generation-1": 1])
    XCTAssertEqual(try TestDatabase(file).value("PRAGMA user_version"), "2")
  }
}
