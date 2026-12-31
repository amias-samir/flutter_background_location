import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/route_detail_service.dart';
import 'package:flutter_background_location_tracker/src/storage/route_compaction_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'test_support.dart';

// Background work must survive one bad route (DAT-2), a cleaned view must
// never copy a segment its source did not finish (DAT-3), and an export a
// crash cut off must not hold its route back for good (DAT-9).

void main() {
  const owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('fbl-backfill-');
    path = '${directory.path}/route.sqlite';
  });
  tearDown(() => directory.delete(recursive: true));

  Future<T> withDatabase<T>(Future<T> Function(Database database) use) async {
    final database = await databaseFactoryFfi.openDatabase(
      path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      return await use(database);
    } finally {
      await database.close();
    }
  }

  /// Completed routes `route-00`… oldest first; the first [broken] of them
  /// have a stored configuration nobody can read.
  Future<RepositoryHarness> routes(int count, {required int broken}) async {
    final harness = RepositoryHarness(path: path);
    await harness.initialize();
    for (var i = 0; i < count; i += 1) {
      final trackId = await harness.createActiveTrack(
        trackId: 'route-${i.toString().padLeft(2, '0')}',
      );
      for (var fix = 0; fix < 3; fix += 1) {
        harness.now = harness.now.add(const Duration(seconds: 5));
        await harness.append(
          trackId: trackId,
          latitude: 27 + fix * 0.0001,
          longitude: 85,
        );
      }
      await harness.repository.completeTrack(trackId, reason: 'finished');
      harness.now = harness.now.add(const Duration(minutes: 1));
    }
    await withDatabase((database) async {
      await database
          .execute('DROP TRIGGER trg_tracking_config_epochs_immutable');
      await database.rawUpdate(
        'UPDATE tracking_configuration_epochs SET quality_policy_version = 4',
      );
      await database.rawUpdate(
        "UPDATE track_summaries SET stops_source = 'pending'",
      );
      for (var i = 0; i < broken; i += 1) {
        final trackId = 'route-${i.toString().padLeft(2, '0')}';
        await database.rawUpdate(
          "UPDATE tracks SET configuration_json = '{' WHERE id = ?",
          <Object?>[trackId],
        );
        await database.rawUpdate(
          "UPDATE tracking_configuration_epochs "
          "SET resolved_configuration_json = '{' WHERE track_id = ?",
          <Object?>[trackId],
        );
      }
    });
    return harness;
  }

  test('DAT-2: routes that fail are passed over by the review backfill',
      () async {
    final harness = await routes(7, broken: 5);
    await RouteDetailService(harness.repository).backfillReviews(batch: 2);
    expect(
      await harness.repository.tracksAwaitingReview(),
      <String>['route-00', 'route-01', 'route-02', 'route-03', 'route-04'],
      reason: 'the two good routes behind the bad ones are reviewed',
    );
    await harness.repository.close();
  });

  test('DAT-2: routes that fail are passed over by the stop backfill',
      () async {
    final harness = await routes(7, broken: 5);
    await RouteDetailService(harness.repository).backfillStops(batch: 2);
    expect(
      await harness.repository.tracksAwaitingStops(),
      <String>['route-00', 'route-01', 'route-02', 'route-03', 'route-04'],
    );
    await harness.repository.close();
  });

  test('a route is reviewed once, however many ask for it at the same time',
      () async {
    final harness = await routes(1, broken: 0);
    final repository = harness.repository;
    await withDatabase((database) async {
      await database.execute('CREATE TABLE made (run_id TEXT)');
      await database.execute(
        'CREATE TRIGGER log_reviews AFTER INSERT ON derived_geometry_runs '
        'BEGIN INSERT INTO made VALUES (NEW.id); END',
      );
    });
    // The end of the route, an export and the background queue.
    await Future.wait(<Future<Object?>>[
      RouteDetailService(repository).ensureReviewed('route-00'),
      RouteDetailService(repository).ensureDetails('route-00'),
      RouteDetailService(repository).backfillReviews(),
    ]);
    expect(await repository.awaitsReview('route-00'), isFalse);
    expect(
      await withDatabase((database) => database.query('made')),
      hasLength(1),
    );
    await repository.close();
  });

  test('DAT-3: a segment the source run saw only part of is derived again',
      () async {
    final harness = RepositoryHarness(path: path);
    await harness.initialize();
    final repository = harness.repository;
    final trackId = await harness.createActiveTrack();
    for (var fix = 0; fix < 20; fix += 1) {
      harness.now = harness.now.add(const Duration(seconds: 5));
      await harness.append(
        trackId: trackId,
        latitude: 27 + fix * 0.0001,
        longitude: 85,
      );
    }
    await repository.pauseTrack(trackId, reason: 'break');
    harness.now = harness.now.add(const Duration(minutes: 1));
    final service = DerivedGeometryService(repository);
    const request = DerivedGeometryRequest(
      name: 'cleaned',
      algorithm: DerivedGeometryAlgorithm.stopAwareRouteCleaning,
    );
    final complete =
        await service.derive(owner: owner, trackId: trackId, request: request);
    // A run whose snapshot was read before the segment's last fixes were
    // stored, but whose row was written after the segment had ended.
    await withDatabase((database) async {
      await database.execute(
        'DROP TRIGGER trg_derived_geometry_run_provenance_immutable',
      );
      await database.rawUpdate(
        'UPDATE derived_geometry_runs SET source_maximum_sequence = 12, '
        'point_count = 12 WHERE id = ?',
        <Object?>[complete.id],
      );
      await database.rawDelete(
        'DELETE FROM derived_geometry_points WHERE run_id = ? '
        'AND sequence > 12',
        <Object?>[complete.id],
      );
    });

    final next =
        await service.derive(owner: owner, trackId: trackId, request: request);
    expect(next.status, DerivedGeometryRunStatus.completed);
    expect(next.pointCount, 20);
    await repository.close();
  });

  group('DAT-9: an export a crash left pending', () {
    Future<List<String>> awaiting() => withDatabase(
          (database) => RouteCompactionStore.tracksAwaitingCompaction(
            database,
            limit: 10,
          ),
        );

    Future<(RepositoryHarness, String)> interruptedExport() async {
      final harness = RepositoryHarness(
        path: path,
        config: const TrackingConfig(),
      );
      await harness.initialize();
      final trackId = await harness.createActiveTrack();
      await harness.repository.completeTrack(trackId, reason: 'finished');
      await harness.repository.beginManagedExport(
        owner: owner,
        trackId: trackId,
        format: TrackExportFormat.gpx,
      );
      await withDatabase(
        (database) => database.rawUpdate(
          "UPDATE tracks SET recording_detail = 'clean'",
        ),
      );
      await harness.repository.close();
      return (harness, trackId);
    }

    Future<void> reopen(DateTime now) async {
      final harness = RepositoryHarness(path: path)..now = now;
      await harness.initialize();
      await harness.repository.close();
    }

    test('is cleared by an open once no export can still be writing it',
        () async {
      final (harness, trackId) = await interruptedExport();
      expect(await awaiting(), isEmpty);
      await reopen(harness.now.add(const Duration(hours: 2)));
      expect(await awaiting(), <String>[trackId]);
    });

    test('is kept while it may belong to a running export', () async {
      final (harness, _) = await interruptedExport();
      await reopen(harness.now.add(const Duration(minutes: 5)));
      expect(await awaiting(), isEmpty);
    });
  });
}
