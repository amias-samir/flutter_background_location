import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker/src/application/route_detail_service.dart';
import 'package:flutter_background_location_tracker/src/application/route_upkeep.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'stop_replay_support.dart';
import 'test_support.dart';

// What ended routes still lack is worked out by one queue per owner: routes
// someone looks at first, one route at a time, and with at most one history
// update a second. Reads never wait for it.

const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');
const _other = TrackingOwner(userId: 'user-2', organizationId: 'org-1');

void main() {
  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('fbl-upkeep-');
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

  /// Completed routes `route-0`… of [_owner], oldest first, then
  /// `other-0`… of [_other], all recorded under older rules, so that each
  /// still needs a review. The first [broken] cannot be read.
  Future<RepositoryHarness> routes(
    int count, {
    int others = 0,
    int broken = 0,
  }) async {
    final harness = RepositoryHarness(path: path);
    await harness.initialize();
    final repository = harness.repository;
    for (var i = 0; i < count + others; i += 1) {
      final mine = i < count;
      final trackId = await repository.createTrack(
        userId: (mine ? _owner : _other).userId,
        organizationId: 'org-1',
        config: const TrackingConfig(),
        requestedTrackId: mine ? 'route-$i' : 'other-${i - count}',
      );
      await repository.markTrackActive(trackId);
      for (var fix = 0; fix < 3; fix += 1) {
        harness.now = harness.now.add(const Duration(seconds: 5));
        await harness.append(
          trackId: trackId,
          latitude: 27 + fix * 0.0001,
          longitude: 85,
        );
      }
      await repository.completeTrack(trackId, reason: 'finished');
      harness.now = harness.now.add(const Duration(minutes: 1));
    }
    await withDatabase((database) async {
      await database
          .execute('DROP TRIGGER trg_tracking_config_epochs_immutable');
      await database.rawUpdate(
        'UPDATE tracking_configuration_epochs SET quality_policy_version = 4',
      );
      for (var i = 0; i < broken; i += 1) {
        await database.rawUpdate(
          "UPDATE tracks SET configuration_json = '{' WHERE id = ?",
          <Object?>['route-$i'],
        );
        await database.rawUpdate(
          'UPDATE tracking_configuration_epochs '
          "SET resolved_configuration_json = '{' WHERE track_id = ?",
          <Object?>['route-$i'],
        );
      }
    });
    return harness;
  }

  /// The routes reviewed so far, in the order they were.
  Future<List<String>> reviewed() => withDatabase(
        (database) async => <String>[
          for (final row in await database.rawQuery(
            'SELECT track_id FROM derived_geometry_runs '
            "WHERE algorithm = 'route_quality_review' ORDER BY rowid",
          ))
            row['track_id']! as String,
        ],
      );

  group('the queue', () {
    test('takes routes someone looks at before the others, a map first',
        () async {
      final harness = await routes(6);
      final repository = harness.repository;
      final cleaned = <String>[];
      final done = Completer<void>();
      var turns = 0;
      late final RouteUpkeep upkeep;
      upkeep = RouteUpkeep(
        owner: _owner,
        details: RouteDetailService(repository),
        turn: () async {
          turns += 1;
          // The oldest route is reviewed already when a list asks for two
          // routes, and a map opens right after it.
          if (turns == 4) {
            upkeep
              ..want(<String>['route-4', 'route-5'])
              ..want(<String>['route-3'], cleanedView: true, first: true);
          }
        },
        cleanView: (trackId) async => cleaned.add(trackId),
        changed: (_) {},
        quietTime: Duration.zero,
      )..catchUp();
      unawaited(() async {
        while ((await repository.tracksAwaitingReview()).isNotEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        done.complete();
      }());
      await done.future.timeout(const Duration(seconds: 30));
      await upkeep.stop();

      final order = await reviewed();
      expect(order, hasLength(6));
      final wanted = order.indexOf('route-3');
      expect(wanted, greaterThan(0), reason: 'the backlog had started');
      expect(
        order.sublist(wanted, wanted + 3),
        <String>['route-3', 'route-4', 'route-5'],
        reason: 'the open map, then the list, then the rest: $order',
      );
      expect(
        <String>[
          for (final id in order)
            if (!<String>['route-3', 'route-4', 'route-5'].contains(id)) id,
        ],
        <String>['route-0', 'route-1', 'route-2'],
        reason: 'the rest is taken oldest first',
      );
      expect(cleaned, <String>['route-3'], reason: 'only a map needs it');
      await repository.close();
    });

    test('serves an opened route while the totals of all are recalculated',
        () async {
      await (await routes(4)).repository.close();
      await withDatabase(
        (database) => database.rawUpdate(
          'UPDATE track_summaries SET summary_version = 1',
        ),
      );
      // The totals of a long history, each behind a fix that goes first.
      final others = Completer<void>();
      final harness = RepositoryHarness(path: path);
      await harness.initialize();
      harness.repository.beforeBackgroundRefresh = () => others.future;
      final cleaned = <String>[];
      final upkeep = RouteUpkeep(
        owner: _owner,
        details: RouteDetailService(harness.repository),
        turn: () async {},
        cleanView: (trackId) async => cleaned.add(trackId),
        changed: (_) {},
        quietTime: Duration.zero,
      )..catchUp();
      Future<void> settle() async {
        for (var i = 0; i < 20; i += 1) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }

      await settle();
      for (final trackId in <String>['route-3', 'route-2']) {
        upkeep.want(<String>[trackId], cleanedView: true, first: true);
        await settle();
        expect(cleaned.last, trackId);
      }
      expect(await reviewed(), <String>['route-3', 'route-2']);
      others.complete();
      while ((await harness.repository.tracksAwaitingReview()).isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await upkeep.stop();
      await harness.repository.close();
    });

    test('stops while the totals of all are recalculated', () async {
      await (await routes(1)).repository.close();
      await withDatabase(
        (database) => database.rawUpdate(
          'UPDATE track_summaries SET summary_version = 1',
        ),
      );
      final harness = RepositoryHarness(path: path);
      await harness.initialize();
      harness.repository.beforeBackgroundRefresh =
          () => Completer<void>().future;
      final upkeep = RouteUpkeep(
        owner: _owner,
        details: RouteDetailService(harness.repository),
        turn: () async {},
        cleanView: (_) async {},
        changed: (_) {},
      )..catchUp();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await upkeep.stop().timeout(const Duration(seconds: 5));
      expect(await reviewed(), isEmpty);
      await harness.repository.close();
    });

    test('tells about its work at most once per quiet time', () async {
      const quietTime = Duration(milliseconds: 300);
      final harness = await routes(8);
      final told = <(Duration, String?)>[];
      final clock = Stopwatch()..start();
      final upkeep = RouteUpkeep(
        owner: _owner,
        details: RouteDetailService(harness.repository),
        turn: () async {},
        cleanView: (_) async {},
        changed: (trackId) => told.add((clock.elapsed, trackId)),
        quietTime: quietTime,
      )..want(<String>[for (var i = 0; i < 8; i += 1) 'route-$i']);
      while ((await harness.repository.tracksAwaitingReview()).isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(quietTime * 2);
      await upkeep.stop();

      expect(told.first.$2, 'route-0', reason: 'the first news comes at once');
      expect(told.length, lessThan(8));
      expect(
        told.map((event) => event.$2),
        contains(null),
        reason: 'several routes changed: every list is out of date',
      );
      for (var i = 1; i < told.length; i += 1) {
        expect(
          told[i].$1 - told[i - 1].$1,
          greaterThanOrEqualTo(quietTime - const Duration(milliseconds: 20)),
        );
      }
      await harness.repository.close();
    });

    test('gives up on a route that cannot be worked out, and says so once',
        () async {
      final harness = await routes(2, broken: 1);
      final repository = harness.repository;
      final told = <String?>[];
      final upkeep = RouteUpkeep(
        owner: _owner,
        details: RouteDetailService(repository),
        turn: () async {},
        cleanView: (_) async => throw StateError('no cleaned view'),
        changed: told.add,
        quietTime: Duration.zero,
      );
      Future<void> settle() async {
        for (var i = 0; i < 20; i += 1) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      }

      upkeep.want(<String>['route-0', 'route-1']);
      while ((await repository.tracksAwaitingReview()).length > 1) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await settle();
      expect(told.where((id) => id == 'route-0'), hasLength(1));
      expect(told.where((id) => id == 'route-1'), hasLength(1));

      // A map whose cleaned view fails tells nobody: the map would read
      // again, ask again and fail again.
      told.clear();
      upkeep.want(<String>['route-1'], cleanedView: true, first: true);
      await settle();
      expect(told, isEmpty);
      await upkeep.stop();
      await repository.close();
    });

    test('ends after the current route, and the next opening goes on',
        () async {
      final harness = await routes(6);
      final repository = harness.repository;
      final told = <String?>[];
      var turns = 0;
      final second = Completer<void>();
      final upkeep = RouteUpkeep(
        owner: _owner,
        details: RouteDetailService(repository),
        turn: () async {
          turns += 1;
          if (turns == 3) second.complete();
        },
        cleanView: (_) async {},
        changed: told.add,
        quietTime: Duration.zero,
      )..catchUp();
      await second.future;
      await upkeep.stop();
      final left = await repository.tracksAwaitingReview();
      expect(left, isNotEmpty);
      final heard = told.length;
      upkeep
        ..want(<String>['route-5'], cleanedView: true, first: true)
        ..catchUp();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(await repository.tracksAwaitingReview(), left);
      expect(told, hasLength(heard), reason: 'nobody listens any more');

      final next = RouteUpkeep(
        owner: _owner,
        details: RouteDetailService(repository),
        turn: () async {},
        cleanView: (_) async {},
        changed: (_) {},
      )..catchUp();
      while ((await repository.tracksAwaitingReview()).isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await next.stop();
      expect((await reviewed()).toSet(), hasLength(6));
      await repository.close();
    });
  });

  group('the controller', () {
    Future<TrackingController> open(RepositoryHarness harness) =>
        TrackingClient.openWithTrips(
          owner: _owner,
          repository: harness.repository,
          trackerAdapter: FakeTrackerAdapter(),
          exportFileWriter: FakeExportFileWriter(),
          clock: () => harness.now,
        );

    test('works for the signed-in owner, and for the next one after a switch',
        () async {
      final harness = await routes(2, others: 2);
      final repository = harness.repository;
      final client = await open(harness);
      while (
          (await repository.tracksAwaitingReview(owner: _owner)).isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        await repository.tracksAwaitingReview(owner: _other),
        hasLength(2),
        reason: 'another account waits until it signs in',
      );

      await client.switchOwner(_other);
      while (
          (await repository.tracksAwaitingReview(owner: _other)).isNotEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(await reviewed(), <String>[
        'route-0',
        'route-1',
        'other-0',
        'other-1',
      ]);
      await client.dispose();
    });

    test('closes without finishing the backlog', () async {
      final harness = await routes(20);
      final client = await open(harness);
      while ((await reviewed()).isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await client.dispose();
      expect(await reviewed(), hasLength(lessThan(20)));
    });
  });

  group('an export', () {
    final t0 = DateTime.utc(2026, 10, 24, 3);

    /// A finished route of two walks around a stay of ten minutes, recorded
    /// under older rules and not reviewed yet.
    Future<StopReplay> finished() async {
      final run = await StopReplay.start(
        t0,
        config: const TrackingConfig(),
        qualityPolicy: 4,
      );
      await run.replay(
        syntheticWalk(
          trackId: run.trackId,
          from: 0,
          to: 120,
          startedAt: t0,
          eventPrefix: 'walk',
        ),
      );
      await run.adapter.stop(trackId: run.trackId, reason: 'day_ended');
      await run.harness.repository
          .completeTrack(run.trackId, reason: 'day_ended');
      expect(
        await run.harness.repository.awaitsReview(run.trackId),
        isTrue,
      );
      return run;
    }

    test('of a route waits for its final numbers', () async {
      final run = await finished();
      final result = await run.client.exportTrack(
        trackId: run.trackId,
        format: TrackExportFormat.geoJson,
      );
      expect(
        await run.harness.repository.awaitsReview(run.trackId),
        isFalse,
        reason: 'the file says what every later read says',
      );
      final summary = (await run.harness.repository.routeSummary(run.trackId))!;
      expect(summary.isPending, isFalse);
      final properties = _properties(run, result.path);
      expect(properties['movingSeconds'], summary.moving.inSeconds);
      expect(properties['stopCount'], summary.stopCount);
    });

    test('of a Trip waits for the final numbers of its days', () async {
      final run = await finished();
      final trips = run.client as TrackingTripController;
      final trip = (await trips.listTripPage(
        const TripQuery(owner: syntheticOwner),
      ))
          .items
          .single;
      await trips.completeTrip(trip.id, reason: 'finished');
      await trips.exportTrip(
        tripId: trip.id,
        format: TrackExportFormat.geoJson,
      );
      expect(await run.harness.repository.awaitsReview(run.trackId), isFalse);
    });
  });
}

Map<String, Object?> _properties(StopReplay run, String path) {
  final writer = run.writer;
  final json = jsonDecode(writer.files[path]!) as Map<String, Object?>;
  final features = json['features']! as List<Object?>;
  for (final feature in features.cast<Map<String, Object?>>()) {
    final properties = feature['properties']! as Map<String, Object?>;
    if (properties.containsKey('movingSeconds')) return properties;
  }
  fail('No feature with the totals of the route.');
}
