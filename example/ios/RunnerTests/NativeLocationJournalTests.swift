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
