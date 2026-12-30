import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'phone_lab.dart';

// Android answers the first damaged page a read comes across by deleting the
// whole route database. Between two checks the phone keeps the file and its
// log open, so what was deleted can be written out as the damaged copy and
// read back. The files here are real: the test phone deletes them by name, as
// Android does, and SQLite leaves the log out of the deleted file, as it does
// on a phone.

const _owner = PhoneLab.firstOwner;

Future<Set<String>> _issues(PhoneLab lab) async {
  final report = await lab.tracking.diagnostics.createSupportReport();
  return report.health.issues.map((issue) => issue.code).toSet();
}

/// A finished route with three fixes and one that records, with two.
Future<(String, String)> _twoRoutes(PhoneLab lab) async {
  lab.packageKeepsDatabase = true;
  await lab.open();
  final finished = await lab.tracking.startNewTrack(
    const TrackStartRequest(owner: _owner, routeId: 'finished'),
  );
  for (var fix = 0; fix < 3; fix += 1) {
    lab.recordFix();
  }
  await lab.settle();
  await lab.tracking.completeCurrentTrack();
  final current = await lab.tracking.startNewTrack(
    const TrackStartRequest(owner: _owner, routeId: 'current'),
  );
  lab.recordFix();
  lab.recordFix();
  await lab.settle();
  return (finished.trackId, current.trackId);
}

/// The fixes stored for the route, counted row by row: the route's own
/// count comes back with the route, before any of its fixes. Null without
/// the route.
Future<int?> _fixes(PhoneLab lab, String trackId) async {
  if (await lab.app.repository.getTrack(trackId) == null) return null;
  final rows = await lab.query(
    'SELECT COUNT(*) AS fixes FROM track_points WHERE track_id = ?',
    <Object?>[trackId],
  );
  return rows.firstOrNull?['fixes'] as int? ?? 0;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a database Android deleted comes back with its routes', () async {
    await PhoneLab.run((lab) async {
      final (finished, current) = await _twoRoutes(lab);

      await lab.app.tracker.androidDeletesRouteDatabase();
      await lab.until(() => File(lab.databasePath).exists());
      await lab.settle();

      expect(File('${lab.databasePath}.damaged').existsSync(), isTrue);
      await lab.until(() async => await _fixes(lab, finished) == 3);
      expect(await _fixes(lab, current), 2);
      expect(await _issues(lab), contains('route_database_replaced'));
      expect(await _issues(lab), isNot(contains('route_database_lost')));

      // The route goes on recording where it was.
      expect(lab.session.isRecordingNow, isTrue);
      lab.recordFix();
      await lab.settle();
      expect(await _fixes(lab, current), 3);
      expect(await lab.lostFixes(), isEmpty);
      final ended = await lab.tracking.completeCurrentTrack();
      expect(ended.track.status, TrackStatus.completed);
    });
  });

  test(
      'the phone keeps the database from before it is opened until the app '
      'closes it', () async {
    await PhoneLab.run((lab) async {
      lab.packageKeepsDatabase = true;
      await lab.open();
      final calls = lab.app.tracker.calls;
      // Kept before the first page is read: the opening reads pages too.
      expect(
        calls.indexOf('prepareRouteDatabase'),
        lessThan(calls.indexOf('applyRouteDatabaseBackup')),
      );
      expect(calls, isNot(contains('routeDatabaseClosing')));

      final tracker = lab.app.tracker;
      await lab.tracking.dispose();
      expect(tracker.calls, contains('routeDatabaseClosing'));
      // What goes from now on, the app deleted itself: nothing is kept.
      await expectLater(
        tracker.androidDeletesRouteDatabase(),
        throwsA(isA<StateError>()),
      );
    });
  });

  test('what the phone could not keep is said, and a new route records',
      () async {
    await PhoneLab.run((lab) async {
      final (finished, current) = await _twoRoutes(lab);

      lab.app.tracker.routeDatabaseRescueFails = true;
      await lab.app.tracker.androidDeletesRouteDatabase();
      await lab.until(() => File(lab.databasePath).exists());
      await lab.settle();

      expect(await _fixes(lab, finished), isNull);
      expect(await _fixes(lab, current), isNull);
      expect(await _issues(lab), contains('route_database_lost'));
      expect(
        await lab.query(
          "SELECT 1 FROM tracking_health_events WHERE type = 'route_database_lost'",
        ),
        hasLength(1),
      );
      // Nobody knows the route the phone recorded any more, so it ends
      // there, as on a phone that was restored without its routes.
      expect(lab.device.capturing, isFalse);
      expect(lab.session.currentTrack, isNull);
      expect(await lab.privateTextSeen(), isEmpty);

      final next = await lab.tracking.startNewTrack(
        const TrackStartRequest(owner: _owner, routeId: 'next'),
      );
      await lab.settle();
      lab.recordFix();
      await lab.settle();
      expect(await _fixes(lab, next.trackId), 1);
      // Said until the app starts again.
      expect(await _issues(lab), contains('route_database_lost'));
    });
  });

  test('an app that ends right after it has its routes at the next start',
      () async {
    await PhoneLab.run((lab) async {
      final (finished, current) = await _twoRoutes(lab);

      // The phone writes the copy at once, before it tells the app.
      await lab.app.tracker.androidDeletesRouteDatabase();
      lab.kill();
      lab.device.restartService();
      lab.recordFix();
      await lab.open();
      await lab.until(() async => await _fixes(lab, finished) == 3);
      await lab.settle();

      expect(await _fixes(lab, current), 3);
      expect(await lab.lostFixes(), isEmpty);
      expect(await _issues(lab), isNot(contains('route_database_lost')));
      expect(lab.session.isRecordingNow, isTrue);
    });
  });

  test('an app that ended before it heard of the loss hears at its start',
      () async {
    await PhoneLab.run((lab) async {
      final (finished, _) = await _twoRoutes(lab);

      lab.app.tracker.routeDatabaseRescueFails = true;
      await lab.app.tracker.androidDeletesRouteDatabase();
      lab.kill();
      lab.device.restartService();
      await lab.open();
      await lab.settle();

      expect(await _fixes(lab, finished), isNull);
      expect(await _issues(lab), contains('route_database_lost'));

      // Told once: the start after that one knows a database again.
      lab.kill();
      await lab.open();
      await lab.settle();
      expect(await _issues(lab), isNot(contains('route_database_lost')));
    });
  });
}
