import 'dart:async';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'native_session_fake.dart';

const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

// What an app sees when the phone finds damage in the route database while a
// route records.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory folder;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    folder = await Directory.systemTemp.createTemp('fbl_damaged_');
    await databaseFactory.setDatabasesPath(folder.path);
  });
  tearDown(() => folder.delete(recursive: true));

  Future<void> until(Future<bool> Function() condition) async {
    for (var attempt = 0; attempt < 500; attempt += 1) {
      if (await condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('Condition was not reached.');
  }

  test('a route goes on, and no fix is lost', () async {
    final device = FakeNativeDevice();
    var now = DateTime.utc(2026, 7, 20, 8);
    var place = 0;
    void walk(int fixes) {
      for (var i = 0; i < fixes; i += 1) {
        now = now.add(const Duration(seconds: 5));
        device.recordFix(now, latitude: 27.7 + (place += 1) * 0.0001);
      }
    }

    Future<TrackingController> open(LeasedFakeTracker tracker) =>
        TrackingClient.open(
          owner: _owner,
          trackerAdapter: tracker,
          exportFileWriter: FakeExportFileWriter(),
          clock: () => now,
        );
    Future<int> stored(TrackingController tracking, String trackId) async =>
        (await tracking.loadTrackBundle(trackId))
            .segments
            .expand((segment) => segment.points)
            .length;

    // A large database is checked while the app runs.
    final checked = Completer<void>();
    final tracker = LeasedFakeTracker(device)
      ..routeDatabaseDamaged = true
      ..routeDatabaseCheck = checked.future;
    final tracking = await open(tracker);
    final finished =
        (await tracking.startNewTrack(const TrackStartRequest(owner: _owner)))
            .track
            .id;
    walk(400);
    await until(() async => await stored(tracking, finished) == 400);
    await tracking.completeCurrentTrack();
    final current =
        (await tracking.startNewTrack(const TrackStartRequest(owner: _owner)))
            .track
            .id;
    walk(300);
    await until(() async => await stored(tracking, current) == 300);

    final changes = <TrackHistoryEvent>[];
    final subscription = tracking.trackHistoryEvents.listen(changes.add);
    checked.complete();
    walk(10);
    await until(
      () async => tracker.calls.contains('setAsideRouteDatabase'),
    );
    walk(10);
    await until(() async {
      try {
        return await stored(tracking, current) == 320 &&
            await stored(tracking, finished) == 400;
      } on Object {
        // Closed for a moment.
        return false;
      }
    });
    expect(tracking.currentSession.currentTrack?.id, current);
    expect(tracking.currentSession.isRecordingNow, isTrue);
    expect(device.journal, isEmpty);

    // Nothing waits for the next opening.
    walk(5);
    await tracking.pauseCurrentTrack();
    expect(await stored(tracking, current), 325);
    await tracking.resumeCurrentTrack();
    walk(5);
    await tracking.completeCurrentTrack();
    final route = await tracking.loadTrackBundle(current);
    expect(route.track.acceptedPointCount, 330);
    expect(route.segments, hasLength(2));
    final report = await tracking.diagnostics.createSupportReport();
    expect(
      report.health.issues.map((issue) => issue.code),
      contains('route_database_replaced'),
    );
    await until(() async => changes.any((change) => change.trackId == null));
    await subscription.cancel();
    await tracking.dispose();
  });
}
