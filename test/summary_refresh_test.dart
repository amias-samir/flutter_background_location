import 'dart:async';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/storage/route_summary_store.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'statement_log.dart';

// FLT-23: a finished route's summary written under an older definition is
// refreshed after the open, not before it returns and not by a read, which
// returns what is stored; a route that can still record is refreshed before.

void main() {
  const owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');
  setUpAll(sqfliteFfiInit);

  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('fbl-summary-');
    path = '${directory.path}/route.sqlite';
  });
  tearDown(() => directory.delete(recursive: true));

  SqliteTrackRepository open() => SqliteTrackRepository(
        path: path,
        databaseFactoryOverride: databaseFactoryFfi,
        singleInstance: false,
      );

  Future<Database> raw() => databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );

  Future<void> record(SqliteTrackRepository repository, String trackId,
      {required bool finish}) async {
    final created = await repository.createTrack(
      userId: 'user-1',
      organizationId: 'org-1',
      config: const TrackingConfig(),
      requestedTrackId: trackId,
    );
    await repository.markTrackActive(created);
    if (finish) await repository.completeTrack(created, reason: 'finished');
  }

  /// Marks every summary as written under an older definition with a wrong
  /// stop count, as a build before a summary-version bump left it.
  Future<void> makeStale() async {
    final database = await raw();
    await database.rawUpdate(
      'UPDATE track_summaries SET summary_version = ?, stop_count = 99',
      <Object?>[RouteSummaryStore.summaryVersion - 1],
    );
    await database.close();
  }

  Future<Map<String, Object?>> row(String trackId) async {
    final database = await raw();
    final rows = await database.query(
      'track_summaries',
      where: 'track_id = ?',
      whereArgs: <Object?>[trackId],
    );
    await database.close();
    return rows.single;
  }

  Future<void> breakConfiguration(String trackId) async {
    final database = await raw();
    await database.execute('DROP TRIGGER trg_tracking_config_epochs_immutable');
    await database.rawUpdate(
      "UPDATE tracking_configuration_epochs SET resolved_configuration_json = '{' "
      'WHERE track_id = ?',
      <Object?>[trackId],
    );
    await database.close();
  }

  test('a finished route is refreshed after the open; an active one before',
      () async {
    final first = open();
    await first.initialize();
    await record(first, 'finished', finish: true);
    await record(first, 'recording', finish: false);
    await first.close();
    await makeStale();

    final reopened = open();
    await reopened.initialize();
    expect(
      (await row('recording'))['summary_version'],
      RouteSummaryStore.summaryVersion,
      reason: 'a route that can still record is current before the open ends',
    );
    await reopened.backgroundSummaryRefresh;
    await reopened.close();
    final finished = await row('finished');
    expect(finished['summary_version'], RouteSummaryStore.summaryVersion);
    expect(finished['stop_count'], 0);
  });

  // DAT-1: the first open after an upgrade from 1.0.0 (schema 14) finds
  // finished routes with no summary at all.
  Future<void> removeSummaries() async {
    final database = await raw();
    await database.delete('track_summaries');
    await database.close();
  }

  test('finished routes with no summary wait for the background too', () async {
    final log = StatementLog();
    final first = open();
    await first.initialize();
    for (var i = 0; i < 5; i += 1) {
      await record(first, 'finished-$i', finish: true);
    }
    await record(first, 'recording', finish: false);
    await first.close();
    await removeSummaries();

    final reopened = SqliteTrackRepository(
      path: path,
      databaseFactoryOverride: log.factory(),
      singleInstance: false,
    );
    await reopened.initialize();
    // MAX(speed) reads every fix of a route: once, for the active one.
    expect(
      log.statements.where((s) => s.$1.contains('MAX(speed)')).length,
      1,
      reason: 'the open never recalculates the finished history',
    );
    await reopened.backgroundSummaryRefresh;
    await reopened.close();
    for (var i = 0; i < 5; i += 1) {
      final finished = await row('finished-$i');
      expect(finished['summary_version'], RouteSummaryStore.summaryVersion);
      expect(finished['stops_source'], TrackStopSource.recorded);
    }
  });

  /// Opens the database with a background pass that never gets its turn, and
  /// returns what [read] wrote.
  Future<List<String>> writesOf(
    Future<void> Function(SqliteTrackRepository repository) read,
  ) async {
    final log = StatementLog();
    final reopened = SqliteTrackRepository(
      path: path,
      databaseFactoryOverride: log.factory(),
      singleInstance: false,
    )..beforeBackgroundRefresh = () => Completer<void>().future;
    await reopened.initialize();
    log.clear();
    await read(reopened);
    final writes = log.writes;
    expect(log.batches, 0);
    await reopened.close();
    return writes;
  }

  test('outdated totals are read at once, marked pending, without a write',
      () async {
    final first = open();
    await first.initialize();
    await record(first, 'finished', finish: true);
    await record(first, 'recording', finish: false);
    final tripId = (await first.listTripPage(
      const TripQuery(owner: owner),
    ))
        .items
        .firstWhere((trip) => trip.currentLegTrackId == 'finished')
        .id;
    await first.close();
    await makeStale();

    final writes = await writesOf((repository) async {
      final route = (await repository.routeSummary('finished'))!;
      expect(route.isPending, isTrue);
      expect(route.stopCount, 99, reason: 'as stored');
      final trip = (await repository.tripSummary(tripId))!;
      expect(trip.isPending, isTrue);
      expect(trip.stopCount, 99);
      final day = await repository.loadTripBundleForOwner(owner, tripId);
      expect(day.summary!.isPending, isTrue);
      expect(
        (await repository.routeMapLeg(owner, 'finished')).summary!.isPending,
        isTrue,
      );
      // A route that still records is never pending.
      expect(
        (await repository.routeSummary('recording'))!.isPending,
        isFalse,
      );
    });
    expect(writes, isEmpty);
  });

  test('a route without totals shows what its own row says', () async {
    var now = DateTime.utc(2026, 11, 2, 8);
    final first = SqliteTrackRepository(
      path: path,
      databaseFactoryOverride: databaseFactoryFfi,
      singleInstance: false,
      clock: () => now,
    );
    await first.initialize();
    await record(first, 'finished', finish: false);
    now = now.add(const Duration(minutes: 40));
    await first.completeTrack('finished', reason: 'finished');
    await first.close();
    await removeSummaries();

    final writes = await writesOf((repository) async {
      final route = (await repository.routeSummary('finished'))!;
      expect(route.isPending, isTrue);
      expect(route.elapsed, const Duration(minutes: 40));
      expect(route.recording, const Duration(minutes: 40));
      expect(route.stopCount, 0);
    });
    expect(writes, isEmpty);
  });

  test('a refreshed route is no longer pending, nor is one that fails',
      () async {
    final first = open();
    await first.initialize();
    await record(first, 'broken', finish: true);
    await record(first, 'fine', finish: true);
    await first.close();
    await makeStale();
    await breakConfiguration('broken');

    final reopened = open();
    await reopened.initialize();
    await reopened.backgroundSummaryRefresh;
    final fine = (await reopened.routeSummary('fine'))!;
    expect(fine.isPending, isFalse);
    expect(fine.stopCount, 0);
    expect((await reopened.routeSummary('broken'))!.isPending, isFalse,
        reason: 'nothing is going on for it any more');
    await reopened.close();
  });

  test('one unreadable route does not end the background pass', () async {
    final first = open();
    await first.initialize();
    await record(first, 'broken', finish: true);
    await record(first, 'later', finish: true);
    await first.close();
    await makeStale();
    await breakConfiguration('broken');

    final reopened = open();
    await reopened.initialize();
    await reopened.backgroundSummaryRefresh;
    await reopened.close();
    expect(
      (await row('later'))['summary_version'],
      RouteSummaryStore.summaryVersion,
    );
  });
}
