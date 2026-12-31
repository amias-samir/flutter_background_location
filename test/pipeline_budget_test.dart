import 'dart:async';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_background_location_tracker/src/application/point_ingest.dart';

import 'statement_log.dart';
import 'stop_replay_support.dart';
import 'test_support.dart';

// FLT-15: the SQLite work one live fix costs. Every statement is a platform
// channel round trip on a device, inside the fsync'd append transaction or
// around it, so a regression here costs battery on every fix. The ceilings
// start at the measured cost and are lowered as the per-fix path is trimmed.

final _t0 = DateTime.utc(2026, 11, 18, 6);

// Measured on 2026-12-28. Like the ceilings per fix, these only go down.
//
// Every opening checks table by table and column by column that the database
// has what this version needs; one stored mark for all of it would do.
const _openingStatements = 149;
const _openingRoundTrips = 149;
const _historyPageStatements = 1;
const _historyCardStatements = 4.0;
const _waitingRoundTrips = 29;
// Two for every fix, although nothing can be drawn in between.
const _waitingSnapshots = 206;

final class _Pipeline {
  _Pipeline(this.log, this.harness, this.adapter, this.client, this.trackId);

  final StatementLog log;
  final RepositoryHarness harness;
  final FakeTrackerAdapter adapter;
  final TrackingTripController client;
  final String trackId;

  static Future<_Pipeline> open(RouteRecordingDetail detail) async {
    final (log, harness, adapter, client) = await _client(detail);
    final started = await client.startTrip(
      const TripStartRequest(
        requestedTripId: 'budget',
        routeId: 'budget',
        config: TrackingConfig(),
      ),
    );
    addTearDown(
      () => client.completeTrip(started.trip.id, reason: 'budget_cleanup'),
    );
    return _Pipeline(log, harness, adapter, client, started.leg.trackId);
  }

  /// A client whose statements are counted, without a route.
  static Future<
      (
        StatementLog,
        RepositoryHarness,
        FakeTrackerAdapter,
        TrackingTripController
      )> _client(RouteRecordingDetail detail) async {
    final log = StatementLog();
    final harness = RepositoryHarness(databaseFactory: log.factory())
      ..now = _t0;
    await harness.initialize();
    final adapter = FakeTrackerAdapter();
    final client = await TrackingClient.openWithTrips(
      owner: syntheticOwner,
      repository: harness.repository,
      trackerAdapter: adapter,
      exportFileWriter: FakeExportFileWriter(),
      configuration: TrackingConfiguration(recordingDetail: detail),
      clock: () => _t0.add(const Duration(hours: 6)),
    );
    addTearDown(() async {
      await client.dispose();
      await harness.repository.close();
    });
    return (log, harness, adapter, client);
  }

  /// A client with [routes] short routes that have ended.
  static Future<_Pipeline> withHistory(int routes) async {
    final (log, harness, adapter, client) =
        await _client(RouteRecordingDetail.clean);
    final pipeline = _Pipeline(log, harness, adapter, client, '');
    for (var route = 0; route < routes; route += 1) {
      final started = await client.startNewTrack(
        const TrackStartRequest(owner: syntheticOwner),
      );
      await pipeline.run(
        syntheticWalk(
          trackId: started.track.id,
          from: 0,
          to: 60,
          startedAt: _t0.add(Duration(minutes: route * 10)),
          eventPrefix: 'route-$route',
        ),
      );
      await client.completeCurrentTrack();
    }
    await pipeline._settle();
    return pipeline;
  }

  /// Emits [route] and waits, without touching the database, until the
  /// client has stored every fix and its trailing work has finished.
  Future<void> run(SyntheticTrackingRoute route) async {
    var stored = 0;
    final done = Completer<void>();
    final subscription = (client as TrackingController).pointStream.listen((_) {
      stored += 1;
      if (stored == route.locations.length && !done.isCompleted) {
        done.complete();
      }
    });
    route.emitChronologicallyTo(adapter);
    await done.future.timeout(const Duration(seconds: 30));
    await subscription.cancel();
    await _settle();
  }

  /// The same, one fix after the other, as a phone delivers them live.
  Future<void> runSlowly(SyntheticTrackingRoute route) async {
    for (final fix in route.locations) {
      final stored = (client as TrackingController).pointStream.first;
      adapter.emitLocation(fix);
      await stored.timeout(const Duration(seconds: 30));
    }
    await _settle();
  }

  /// Waits until no statement has run for a few event-loop turns: session
  /// snapshots after a commit are published without being awaited.
  Future<void> _settle() async {
    var quiet = 0;
    var seen = log.roundTrips;
    while (quiet < 5) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      if (log.roundTrips == seen) {
        quiet += 1;
      } else {
        quiet = 0;
        seen = log.roundTrips;
      }
    }
  }
}

/// Statements and round trips per fix while [route] is recorded, after a
/// warm-up walk so caches, the decision engine and the summary rows exist.
Future<(double, double)> _perFix(
  RouteRecordingDetail detail,
  SyntheticTrackingRoute Function(String trackId) route, {
  bool steps = false,
  bool slowly = false,
}) async {
  final pipeline = await _Pipeline.open(detail);
  final warm = syntheticWalk(
    trackId: pipeline.trackId,
    from: 0,
    to: 60,
    startedAt: _t0,
    eventPrefix: 'warm',
  );
  await pipeline.run(steps ? _withSteps(warm, 0) : warm);
  pipeline.log.clear();
  final measured = route(pipeline.trackId);
  await (slowly ? pipeline.runSlowly(measured) : pipeline.run(measured));
  final fixes = measured.locations.length;
  return (
    pipeline.log.totalStatements / fixes,
    pipeline.log.roundTrips / fixes,
  );
}

SyntheticTrackingRoute _steadyWalk(String trackId) => syntheticWalk(
      trackId: trackId,
      from: 66,
      to: 306,
      startedAt: _t0.add(const Duration(seconds: 55)),
      eventPrefix: 'steady',
    );

/// [route] with a cumulative step count on every fix, as devices with an
/// activity permission send: eight steps per five-second fix.
SyntheticTrackingRoute _withSteps(SyntheticTrackingRoute route, int first) =>
    SyntheticTrackingRoute(<LocationSample>[
      for (final (index, fix) in route.locations.indexed)
        LocationSample(
          latitude: fix.latitude,
          longitude: fix.longitude,
          capturedAt: fix.capturedAt,
          horizontalAccuracy: fix.horizontalAccuracy,
          verticalAccuracy: fix.verticalAccuracy,
          speed: fix.speed,
          speedAccuracy: fix.speedAccuracy,
          provider: fix.provider,
          eventId: fix.eventId,
          trackId: fix.trackId,
          capturedActivity: fix.capturedActivity,
          nativeReceivedAt: fix.nativeReceivedAt,
          providerTimeDeltaMsAtReceipt: fix.providerTimeDeltaMsAtReceipt,
          captureGenerationId: fix.captureGenerationId,
          nativeLifecycle: fix.nativeLifecycle,
          mockDetectionAvailable: fix.mockDetectionAvailable,
          stepCount: first + index * 8,
        ),
    ], route.activities);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => pointBatchLimit = null);

  // What the route database runs at every start of the app before a route
  // can be shown, however many it holds. The client's own questions to the
  // phone and to the database come on top and have no ceiling here. On a
  // phone each round trip is a platform channel call.
  test('opening a database that is up to date stays within its budget',
      () async {
    final folder = await Directory.systemTemp.createTemp('fbl-budget-');
    addTearDown(() => folder.delete(recursive: true));
    Future<StatementLog> opening(String name, int routes) async {
      final path = '${folder.path}/$name.sqlite';
      final first = RepositoryHarness(path: path)..now = _t0;
      await first.initialize();
      for (var route = 1; route < routes; route += 1) {
        final finished = await first.createActiveTrack(trackId: 'route-$route');
        await first.repository.completeTrack(finished, reason: 'done');
      }
      await first.createActiveTrack();
      await first.repository.close();

      final log = StatementLog();
      final again =
          RepositoryHarness(path: path, databaseFactory: log.factory())
            ..now = _t0;
      await again.initialize();
      addTearDown(() => again.repository.close());
      return log;
    }

    final log = await opening('one', 1);
    // ignore: avoid_print
    print('FLT-15 opening: ${log.totalStatements} statements, '
        '${log.roundTrips} round trips');
    expect(log.totalStatements, lessThanOrEqualTo(_openingStatements));
    expect(log.roundTrips, lessThanOrEqualTo(_openingRoundTrips));

    // No statement per route.
    final many = await opening('many', 30);
    expect(many.totalStatements, log.totalStatements);
    expect(many.roundTrips, log.roundTrips);
  });

  // A page costs the same however many routes it shows; a card of it reads
  // what is stored.
  test('a page of the history stays within its budget', () async {
    final pipeline = await _Pipeline.withHistory(12);
    final client = pipeline.client as TrackingController;
    Future<(int, double)> cost(int routes) async {
      pipeline.log.clear();
      final page = await client.listTrackPage(TrackQuery(limit: routes));
      expect(page.items, hasLength(routes));
      final forPage = pipeline.log.totalStatements;
      pipeline.log.clear();
      for (final track in page.items) {
        await client.summaries.routeSummary(track.id);
      }
      return (forPage, pipeline.log.totalStatements / routes);
    }

    final (few, _) = await cost(5);
    final (page, perCard) = await cost(10);
    // ignore: avoid_print
    print('FLT-15 history: $page statements for a page, '
        '${perCard.toStringAsFixed(1)} for each card');
    expect(page, few);
    expect(page, lessThanOrEqualTo(_historyPageStatements));
    expect(perCard, lessThanOrEqualTo(_historyCardStatements));
    expect(pipeline.log.writes, isEmpty);
  });

  // On a phone every round trip is a turn of the event loop, and every
  // snapshot of the session is work for the screen.
  test('100 waiting fixes stay within their budget of turns', () async {
    final pipeline = await _Pipeline.open(RouteRecordingDetail.clean);
    await pipeline.run(
      syntheticWalk(
        trackId: pipeline.trackId,
        from: 0,
        to: 60,
        startedAt: _t0,
        eventPrefix: 'warm',
      ),
    );
    var snapshots = 0;
    final shown = (pipeline.client as TrackingController)
        .sessionStream
        .listen((_) => snapshots += 1);
    addTearDown(shown.cancel);
    pipeline.log.clear();
    final waiting = syntheticWalk(
      trackId: pipeline.trackId,
      from: 66,
      to: 660,
      startedAt: _t0.add(const Duration(seconds: 55)),
      eventPrefix: 'waiting',
    );
    expect(waiting.locations, hasLength(100));
    await pipeline.run(waiting);
    // ignore: avoid_print
    print('FLT-15 100 waiting fixes: ${pipeline.log.roundTrips} round trips, '
        '$snapshots snapshots of the session');
    expect(pipeline.log.roundTrips, lessThanOrEqualTo(_waitingRoundTrips));
    expect(snapshots, lessThanOrEqualTo(_waitingSnapshots));
  });

  // The most statements and round trips per fix, and the same with a step
  // count on every fix.
  for (final (mode, batchLimit, slowly, most, mostWithSteps)
      in <(String, int?, bool, (double, double), (double, double))>[
    // Without batches, for a fix that needs the slower path. Before the
    // statement diet (2026-11-18): 25 per steady fix, about 35 with a step
    // count.
    ('per fix', 1, false, (16, 13), (21, 16)),
    // One live fix after the other: 18 round trips, and 24 with steps, until
    // the reads of its decision served its row too, and reads and writes went
    // together (2026-12-27).
    ('one by one', null, true, (14, 5), (18, 5)),
    // Waiting fixes in one transaction (FLT-02): 15 and 21 round trips until
    // the route's state stayed in memory and its rows were changed once per
    // batch. At most 3 is the promise.
    ('waiting', null, false, (2.1, 0.45), (2.3, 0.45)),
  ]) {
    for (final detail in <RouteRecordingDetail>[
      RouteRecordingDetail.clean,
      RouteRecordingDetail.full,
    ]) {
      for (final (steps, ceiling) in <(bool, (double, double))>[
        (false, most),
        (true, mostWithSteps),
      ]) {
        test(
            'a walking fix stays within its SQLite budget (${detail.name}, '
            '$mode${steps ? ', with steps' : ''})', () async {
          pointBatchLimit = batchLimit;
          final (statements, roundTrips) = await _perFix(
            detail,
            steps
                ? (trackId) => _withSteps(_steadyWalk(trackId), 100)
                : _steadyWalk,
            steps: steps,
            slowly: slowly,
          );
          // ignore: avoid_print
          print('FLT-15 ${detail.name} $mode${steps ? ' with steps' : ''}: '
              '${statements.toStringAsFixed(1)} statements, '
              '${roundTrips.toStringAsFixed(1)} round trips per fix');
          expect(statements, lessThanOrEqualTo(ceiling.$1));
          expect(roundTrips, lessThanOrEqualTo(ceiling.$2));
        });
      }
    }
  }
}
