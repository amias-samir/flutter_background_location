import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker_advanced.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'stop_replay_support.dart';
import 'test_support.dart';

/// Schema 17: route details kept in the database as a route records.
void main() {
  final t0 = DateTime.utc(2026, 10, 20, 2);
  const metersPerDegree = syntheticMetersPerDegree;

  PointWriteRequest fix(
    String trackId,
    int second, {
    bool accepted = true,
    double north = 0,
    double? speed,
    double? speedAccuracy,
    String? reason,
    int flags = TrackPointQualityFlag.none,
  }) =>
      PointWriteRequest(
        trackId: trackId,
        sample: LocationSample(
          latitude: 0.5 + north / metersPerDegree,
          longitude: 0.5,
          capturedAt: t0.add(Duration(seconds: second)),
          horizontalAccuracy: 4,
          speed: speed,
          speedAccuracy: speedAccuracy,
          provider: 'fused',
          eventId: 'fix-$second',
          trackId: trackId,
        ),
        activity: const ActivitySnapshot.unknown(),
        motionState: MotionState.unknown,
        accepted: accepted,
        qualityFlags: flags,
        rejectionReason: reason,
        qualityPolicyVersion: 4,
      );

  PointWriteRequest held(String trackId, int second, {double north = 0}) => fix(
        trackId,
        second,
        accepted: false,
        north: north,
        reason: FixQualityIssue.stationaryHold,
        flags: TrackPointQualityFlag.duringStop,
      );

  TrackStopOpen open(int second, {double north = 0}) => TrackStopOpen(
        kind: TrackStopKind.dwell,
        latitude: 0.5 + north / metersPerDegree,
        longitude: 0.5,
        centreSigmaMeters: 2,
        radiusMeters: 25,
        startedAt: t0.add(Duration(seconds: second)),
        qualityPolicyVersion: 4,
      );

  group('stops, one row per visit', () {
    late RepositoryHarness harness;
    late String trackId;

    setUp(() async {
      harness = RepositoryHarness()..now = t0;
      await harness.initialize();
      trackId = await harness.createActiveTrack(trackId: 'visits');
    });

    tearDown(() => harness.repository.close());

    Future<void> stay(int from, int to, {double north = 0}) async {
      final repository = harness.repository;
      await repository.appendPointWithStop(
        held(trackId, from + 130, north: north),
        null,
        open(from, north: north),
      );
      await repository.appendPointWithStop(
        fix(trackId, to, north: north + 40),
        null,
        const TrackStopClose(departure: true),
      );
    }

    test('a stay continuing the place extends its row', () async {
      await harness.repository.appendPoint(fix(trackId, 0));
      await stay(10, 400);
      await stay(430, 900, north: 30);
      final stops = await harness.repository.listTrackStops(trackId);
      expect(stops, hasLength(1));
      expect(stops.single.startedAt, t0.add(const Duration(seconds: 10)));
      expect(stops.single.endedAt, t0.add(const Duration(seconds: 900)));
      expect(stops.single.evidenceCount, 2);
    });

    test('a later or distant stay is a new row', () async {
      await harness.repository.appendPoint(fix(trackId, 0));
      await stay(10, 400);
      await stay(400 + 200, 900, north: 10);
      await stay(930, 1300, north: 200);
      expect(await harness.repository.listTrackStops(trackId), hasLength(3));
    });

    test('a fix elsewhere does not lengthen the stop a route ends with',
        () async {
      final repository = harness.repository;
      await repository.appendPoint(fix(trackId, 0));
      await repository.appendPointWithStop(held(trackId, 330), null, open(5));
      await repository.appendPoint(fix(trackId, 900,
          accepted: false, north: 4000, reason: 'poor_accuracy'));
      harness.now = t0.add(const Duration(seconds: 1000));
      await repository.completeTrack(trackId, reason: 'finished');
      final stop = (await repository.listTrackStops(trackId)).single;
      expect(stop.endedAt, t0.add(const Duration(seconds: 330)));
    });
  });

  group('summary', () {
    test('kept live as a route records, equal to a full recompute', () async {
      // The current rules, in a file the test can also open itself.
      final run = await StopReplay.start(
        t0,
        config: const TrackingConfig(),
        qualityPolicy: 5,
      );
      final walk = syntheticWalk(
        trackId: run.trackId,
        from: -150,
        to: 0,
        startedAt: t0,
        eventPrefix: 'arrive',
      );
      final stopAt = walk.locations.last.capturedAt.add(
        const Duration(seconds: 5),
      );
      final stop = SyntheticTrackingRoute.pocketStop(
        duration: const Duration(minutes: 6),
        startedAt: stopAt,
        trackId: run.trackId,
      );
      final leave = syntheticWalk(
        trackId: run.trackId,
        from: 0,
        to: 150,
        startedAt: stopAt.add(const Duration(minutes: 6, seconds: 5)),
        eventPrefix: 'leave',
        enterTransition: true,
      );
      await run.replay(walk.followedBy(stop).followedBy(leave));
      final repository = run.harness.repository;

      final live = (await repository.routeSummary(run.trackId))!;
      expect(live.stopCount, 1);
      expect(live.stopped, greaterThan(const Duration(minutes: 5)));
      expect(live.moving, live.recording - live.stopped);
      expect(live.firstFixAt, walk.locations.first.capturedAt);
      expect(live.lastFixAt, leave.locations.last.capturedAt);
      expect(live.maxSpeedMetersPerSecond, isNotNull);
      expect(live.stopsSource, TrackStopSource.recorded);
      expect(live.acceptedPointCount, greaterThan(40));

      // Every field, as the fault matrix and the batch tests ask it.
      expect(
          await totalsThatDiffer(repository, <String>[run.trackId]), isEmpty);

      final bundle = await repository.loadTrackBundle(run.trackId);
      expect(bundle.summary?.stopCount, 1);

      // The check itself: totals somebody wrote wrong are named.
      final raw = await databaseFactoryFfi.openDatabase(
        run.databasePath!,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await raw.rawUpdate(
        'UPDATE track_summaries SET stop_count = stop_count + 1, '
        'recording_ms = recording_ms + 1000, max_speed_mps = NULL '
        'WHERE track_id = ?',
        <Object?>[run.trackId],
      );
      await raw.close();
      expect(
        (await totalsThatDiffer(repository, <String>[run.trackId]))
            .map((difference) => difference.split(':').first),
        <String>[
          '${run.trackId} recording',
          '${run.trackId} stops',
          '${run.trackId} maxSpeed',
        ],
      );

      // The recalculation takes these from the route's own row, so they are
      // counted again from the fixes.
      final again = await databaseFactoryFfi.openDatabase(
        run.databasePath!,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await again.rawUpdate(
        'UPDATE tracks SET accepted_point_count = accepted_point_count + 1, '
        'rejected_point_count = rejected_point_count + 2, '
        'segment_count = segment_count + 1, '
        'total_distance_m = total_distance_m + 5 '
        'WHERE id = ?',
        <Object?>[run.trackId],
      );
      expect(
        (await totalsThatDiffer(repository, <String>[run.trackId]))
            .map((difference) => difference.split(':').first),
        containsAll(<String>[
          '${run.trackId} acceptedPoints',
          '${run.trackId} rejectedPoints',
          '${run.trackId} segments',
          '${run.trackId} distance',
        ]),
      );
      await again.close();
    });

    test('a paused route keeps its recording time; Trip totals cover the legs',
        () async {
      final harness = RepositoryHarness()..now = t0;
      await harness.initialize();
      addTearDown(harness.repository.close);
      final trackId = await harness.createActiveTrack(trackId: 'paused');
      final repository = harness.repository;
      await repository.appendPoint(fix(trackId, 0, speed: 1.4));
      await repository.appendPoint(
        fix(trackId, 60, north: 80, speed: 1.6, speedAccuracy: 0.5),
      );
      // Implausibly precise but too fast: ignored for the maximum.
      await repository.appendPoint(
        fix(trackId, 65, north: 81, speed: 90, speedAccuracy: 0.5),
      );
      harness.now = t0.add(const Duration(seconds: 120));
      await repository.pauseTrack(trackId, reason: 'break');
      final paused = (await repository.routeSummary(trackId))!;
      // Up to the newest fix: nothing says what happened after it.
      expect(paused.recording, const Duration(seconds: 65));
      expect(paused.maxSpeedMetersPerSecond, 1.6);
      expect(paused.distanceMeters, greaterThan(70));

      final trip = (await repository.tripSummary(trackId))!;
      expect(trip.legCount, 1);
      expect(trip.recording, paused.recording);
      expect(trip.distanceMeters, paused.distanceMeters);
      expect(trip.stepCount, isNull);
    });
  });

  group('recording time', () {
    late RepositoryHarness harness;
    late SqliteTrackRepository repository;
    late String trackId;

    setUp(() async {
      harness = RepositoryHarness()..now = t0;
      await harness.initialize();
      repository = harness.repository;
      trackId = await harness.createActiveTrack(trackId: 'time');
    });
    tearDown(() => repository.close());

    /// Location came back after hours: the route goes on in a new segment.
    const continues = TrackingContinuityDecision(
      cause: TrackingGapCause.permissionOrServiceLoss,
      treatment: TrackingGapTreatment.startNewSegment,
      excludeConnectorFromMeasuredDistance: true,
      policyVersion: 4,
    );

    /// The live totals, which a full recompute must not change.
    Future<RouteSummary> summary() async {
      final live = (await repository.routeSummary(trackId))!;
      await repository.refreshRouteSummary(trackId);
      final recomputed = (await repository.routeSummary(trackId))!;
      expect(recomputed.recording, live.recording);
      expect(recomputed.moving, live.moving);
      expect(recomputed.stopped, live.stopped);
      return live;
    }

    test('leaves out the hours the phone waited for location', () async {
      await repository.appendPoint(fix(trackId, 0));
      await repository.appendPoint(fix(trackId, 60, north: 80));
      await repository.appendPointWithContinuity(
        fix(trackId, 3 * 3600, north: 500),
        continues,
      );
      await repository.appendPoint(fix(trackId, 3 * 3600 + 30, north: 540));

      final bundle = await repository.loadTrackBundle(trackId);
      expect(bundle.segments, hasLength(2));
      expect(
        bundle.segments.first.segment.endedAt,
        t0.add(const Duration(seconds: 60)),
      );
      final totals = await summary();
      expect(totals.recording, const Duration(seconds: 90));
      expect(totals.moving, const Duration(seconds: 90));
    });

    test('counts a stop in full, also while nothing was recorded', () async {
      await repository.appendPoint(fix(trackId, 0));
      await repository.appendPoint(fix(trackId, 60, north: 80));
      await repository.appendPointWithStop(
        held(trackId, 600, north: 80),
        null,
        open(60, north: 80),
      );
      // The phone was off for two hours and never moved.
      await repository.appendPointWithStop(
        fix(trackId, 7800, north: 200),
        continues,
        const TrackStopClose(departure: true),
      );
      await repository.appendPoint(fix(trackId, 7860, north: 280));

      final totals = await summary();
      expect(totals.stopped, const Duration(seconds: 7740));
      expect(totals.recording, const Duration(seconds: 7860));
      expect(totals.moving, const Duration(seconds: 120));
    });

    test('counts both sides of a clock that was set back', () async {
      await repository.appendPoint(fix(trackId, 3600));
      await repository.appendPoint(fix(trackId, 3660, north: 80));
      await repository.appendPoint(fix(trackId, 1000, accepted: false));
      await repository.appendPointWithContinuity(
        fix(trackId, 1010, north: 90),
        continues,
      );
      await repository.appendPoint(fix(trackId, 1070, north: 170));
      harness.now = t0.add(const Duration(seconds: 1080));
      await repository.completeTrack(trackId, reason: 'finished');

      final bundle = await repository.loadTrackBundle(trackId);
      expect(
        bundle.segments.first.segment.endedAt,
        t0.add(const Duration(seconds: 3660)),
      );
      // The route started an hour before its first fix.
      expect(
        (await summary()).recording,
        const Duration(seconds: 3660 + 60),
      );
    });
  });

  test('recording time of a route stored by an older build is corrected',
      () async {
    final directory = await Directory.systemTemp.createTemp('fbl-time-');
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/route.sqlite';
    final older = RepositoryHarness(path: path)..now = t0;
    await older.initialize();
    final trackId = await older.createActiveTrack(trackId: 'older');
    await older.repository.appendPoint(fix(trackId, 0));
    await older.repository.appendPoint(fix(trackId, 60, north: 80));
    await older.repository.interruptTrack(trackId, reason: 'noticed_later');
    await older.repository.close();
    // It stored when the interruption was noticed, the next morning.
    final noticed = const Duration(hours: 9);
    final database = await databaseFactoryFfi.openDatabase(path);
    await database.update('track_segments', <String, Object?>{
      'ended_at': t0.add(noticed).toIso8601String(),
    });
    await database.update('track_summaries', <String, Object?>{
      'summary_version': 2,
      'recording_ms': noticed.inMilliseconds,
      'moving_ms': noticed.inMilliseconds,
    });
    await database.close();

    final newer = RepositoryHarness(path: path)..now = t0.add(noticed);
    await newer.initialize();
    addTearDown(newer.repository.close);
    final totals = (await newer.repository.routeSummary(trackId))!;
    expect(totals.recording, const Duration(seconds: 60));
    expect(totals.moving, const Duration(seconds: 60));
  });

  test('ending the day closes a current stop', () async {
    final harness = RepositoryHarness()..now = t0;
    await harness.initialize();
    final adapter = FakeTrackerAdapter();
    final controller = await TrackingClient.openWithTrips(
      owner: syntheticOwner,
      repository: harness.repository,
      trackerAdapter: adapter,
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(controller.dispose);
    final started = await controller.startTrip(
      const TripStartRequest(routeId: 'end_day', operationId: 'start-end-day'),
    );
    final trackId = started.leg.trackId;
    await harness.repository.appendPoint(fix(trackId, 0));
    await harness.repository.appendPointWithStop(
      held(trackId, 130),
      null,
      open(5),
    );
    harness.now = t0.add(const Duration(minutes: 5));
    await controller.endCurrentDay(operationId: 'end-day-1');
    final stop = (await harness.repository.listTrackStops(trackId)).single;
    expect(stop.isOpen, isFalse);
    expect(stop.endedAt, t0.add(const Duration(seconds: 130)));
  });

  group('upgrading from schema 16', () {
    late Directory directory;

    setUp(() async {
      sqfliteFfiInit();
      directory = await Directory.systemTemp.createTemp('fbl-v17-');
    });

    tearDown(() => directory.delete(recursive: true));

    test('consolidates split stops, fills decisions and computes summaries',
        () async {
      final path = '${directory.path}/route.sqlite';
      SqliteTrackRepository open16() => SqliteTrackRepository(
            path: path,
            databaseFactoryOverride: databaseFactoryFfi,
            singleInstance: false,
          );
      final repository = open16();
      await repository.initialize();
      final trackId = await repository.createTrack(
        userId: 'user',
        organizationId: 'org',
        config: const TrackingConfig(),
        requestedTrackId: 'upgraded',
      );
      await repository.markTrackActive(trackId);
      await repository.appendPoint(fix(trackId, 0));
      await repository.appendPointWithStop(held(trackId, 130), null, open(5));
      await repository.appendPointWithStop(
        fix(trackId, 400, north: 40),
        null,
        const TrackStopClose(departure: true),
      );
      await repository.completeTrack(trackId, reason: 'done');
      await repository.close();

      // As schema 16 left it: a visit split into two rows, no stored
      // decisions and no summaries.
      final raw = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      final row = (await raw.query('track_stops')).single;
      await raw.insert('track_stops', <String, Object?>{
        ...row,
        'id': 'second-stay',
        'started_at': t0.add(const Duration(seconds: 430)).toIso8601String(),
        'last_seen_at': t0.add(const Duration(seconds: 800)).toIso8601String(),
        'ended_at': t0.add(const Duration(seconds: 820)).toIso8601String(),
        'departure_point_id': null,
      });
      await raw.execute('UPDATE track_continuity_gaps SET visible = NULL');
      await raw.execute('UPDATE track_quality_runs SET stop_evidence = NULL');
      await raw.execute('DELETE FROM track_summaries');
      await raw.execute('DELETE FROM trip_summaries');
      await raw.setVersion(16);
      await raw.close();

      final upgraded = open16();
      await upgraded.initialize();
      await upgraded.backgroundSummaryRefresh;
      final stops = await upgraded.listTrackStops(trackId);
      expect(stops, hasLength(1));
      expect(stops.single.endedAt, t0.add(const Duration(seconds: 820)));
      final summary = (await upgraded.routeSummary(trackId))!;
      expect(summary.stopCount, 1);
      expect(summary.stopsSource, TrackStopSource.recorded);
      expect(summary.stopEvidenceRunCount, 1);
      await upgraded.close();

      final inspected = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      expect(await inspected.getVersion(), 21);
      expect(
        await inspected.rawQuery(
          'SELECT id FROM track_quality_runs WHERE stop_evidence IS NULL',
        ),
        isEmpty,
      );
      await inspected.close();
    });
  });

  test('the visible-gap rule marks holes, not stops', () {
    bool visible(TrackingGapCause cause, {int seconds = 10, double m = 20}) =>
        TrackingContinuityGap.visibleFor(
          cause: cause,
          providerGap: Duration(seconds: seconds),
          straightLineDistanceMeters: m,
        );
    expect(visible(TrackingGapCause.explicitPause), isTrue);
    expect(visible(TrackingGapCause.acceptedFixRejectionRun), isFalse);
    expect(
        visible(TrackingGapCause.acceptedFixRejectionRun, seconds: 60), isTrue);
    expect(visible(TrackingGapCause.unknown, m: 150), isTrue);
    expect(
      visible(TrackingGapCause.expectedStationarySuppression, seconds: 900),
      isFalse,
      reason: 'a stop or pause is no hole',
    );
  });
}
