import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker_advanced.dart';
import 'package:flutter_background_location_tracker/src/storage/derived_path_codec.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'point_layout_support.dart';
import 'statement_log.dart';

// Schema 21: values that repeat on every point are stored once, readings in
// their own table, derived views packed. No reader may see a difference, on
// any route, at any moment of the conversion.

const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

void main() {
  setUpAll(sqfliteFfiInit);

  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('fbl-schema21-');
    path = '${directory.path}/route.sqlite';
  });
  tearDown(() => directory.delete(recursive: true));

  Future<SqliteTrackRepository> open({
    String? at,
    DatabaseFactory? factory,
  }) async {
    var id = 0;
    final random = math.Random(at.hashCode);
    final repository = SqliteTrackRepository(
      path: at ?? path,
      databaseFactoryOverride: factory ?? databaseFactoryFfi,
      clock: () => layoutStart.add(const Duration(hours: 9)),
      idGenerator: () => '${(id++).toRadixString(16).padLeft(8, '0')}-'
          '${random.nextInt(1 << 32).toRadixString(16).padLeft(27, '0')}',
      singleInstance: false,
    );
    await repository.initialize();
    return repository;
  }

  Future<T> raw<T>(Future<T> Function(Database database) use) async {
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

  Future<void> record(
    SqliteTrackRepository repository,
    String trackId,
    int fixes, {
    int seed = 1,
  }) async {
    await repository.createTrack(
      userId: _owner.userId,
      organizationId: _owner.organizationId,
      config: const TrackingConfig(),
      requestedTrackId: trackId,
    );
    await repository.markTrackActive(trackId);
    await storeFixes(
      repository,
      trackId,
      phoneFixes(trackId, fixes, seed: seed),
    );
    await repository.completeTrack(trackId, reason: 'done');
  }

  Future<DerivedGeometryRun> clean(
    SqliteTrackRepository repository,
    String trackId,
  ) =>
      DerivedGeometryService(repository).derive(
        owner: _owner,
        trackId: trackId,
        request: const DerivedGeometryRequest(
          algorithm: DerivedGeometryAlgorithm.stopAwareRouteCleaning,
        ),
      );

  test('a point reads back exactly as it was stored', () async {
    final repository = await open();
    await repository.createTrack(
      userId: 'user-1',
      organizationId: 'org-1',
      config: const TrackingConfig(),
      requestedTrackId: 'route',
    );
    await repository.markTrackActive('route');
    final fixes = phoneFixes('route', 520);
    await storeFixes(repository, 'route', fixes);

    final points = <TrackPoint>[
      for (final segment
          in (await repository.loadTrackBundle('route')).segments)
        ...segment.points,
    ];
    expect(points, hasLength(fixes.length));
    for (final (index, point) in points.indexed) {
      final fix = fixes[index];
      expect(point.provider, fix.provider);
      expect(point.captureGenerationId, fix.captureGenerationId);
      expect(point.monotonicDomainId, fix.monotonicDomainId);
      expect(point.nativeSessionStartedAt, fix.nativeSessionStartedAt);
      expect(point.samplingProfile, fix.samplingProfile);
      expect(point.activitySource, fix.capturedActivity!.source);
      expect(point.isProducedByAccessory, fix.isProducedByAccessory);
      expect(point.activityReadings.length, fix.activityReadings.length);
      expect(point.qualityPolicyVersion, TrackingPolicyVersions.qualityPolicy);
    }
    expect(
      await repository.storedFixCounts('route'),
      <String, int>{
        for (final fix in fixes)
          fix.captureGenerationId!: fixes
              .where((other) =>
                  other.captureGenerationId == fix.captureGenerationId)
              .length,
      },
    );
    await repository.close();
    await raw((database) async {
      expect(
        (await database.rawQuery('SELECT COUNT(*) AS n FROM capture_contexts'))
            .single['n'],
        lessThan(10),
        reason: 'one row for each combination, not for each point',
      );
      expect(
        await database.query('track_points', where: 'provider IS NOT NULL'),
        isEmpty,
      );
    });
  });

  test('packing older routes changes no value anybody reads', () async {
    var repository = await open();
    await record(repository, 'route', 2300);
    await record(repository, 'other', 300, seed: 2);
    final run = await clean(repository, 'route');
    // A review keeps other fixes than the recording, at their own place.
    final kept = <TrackPoint>[
      for (final segment
          in (await repository.loadTrackBundle('route')).segments)
        for (final point in segment.points)
          if (point.sequence % 5 != 0) point,
    ];
    final review = (await repository.storeRouteReview(
      RouteReview(
        trackId: 'route',
        sourceMaximumSequence: 2300,
        keptPoints: kept,
        stops: const <TrackStop>[],
        qualityRuns: const <ReviewedQualityRun>[],
        gaps: const <ReviewedGap>[],
        correctedDistanceMeters: 1,
        stepGenerations: const <ReviewedStepGeneration>[],
      ),
    ))!;
    Future<List<Object?>> views() async => <Object?>[
          await repository.derivedPathMeters(run.id),
          await repository.derivedPathMeters(review),
          (await repository.keptPointIdsOf(review)).toList()..sort(),
          for (final (cleanedRunId, reviewRunId) in <(String?, String?)>[
            (null, null),
            (run.id, null),
            (run.id, review),
          ])
            for (final row in await repository.routeMapPointPage(
              trackId: 'route',
              afterSequence: 900,
              upperSequence: 1700,
              limit: 500,
              cleanedRunId: cleanedRunId,
              reviewRunId: reviewRunId,
            ))
              (
                row.point.sequence,
                row.point.latitude,
                row.point.longitude,
                row.cleanedLatitude,
                row.cleanedLongitude,
              ),
        ];
    final recorded = await views();
    expect(recorded[1], greaterThan(5000));
    await repository.close();
    await raw(toOlderLayout);

    repository = await open();
    final before = await storedValues(repository, 'route');
    final otherBefore = await storedValues(repository, 'other');
    expect(await views(), recorded);
    expect(
      await repository.tracksAwaitingPacking(),
      unorderedEquals(<String>['route', 'other']),
    );

    // Read it all again after every step.
    var steps = 0;
    await repository.packTrack(
      'route',
      betweenSteps: () async {
        steps += 1;
        expect(await storedValues(repository, 'route'), before);
        expect(await views(), recorded);
      },
    );
    expect(steps, greaterThan(5));
    await packAll(repository);
    expect(await repository.tracksAwaitingPacking(), isEmpty);
    expect(await storedValues(repository, 'route'), before);
    expect(await storedValues(repository, 'other'), otherBefore);
    expect(await views(), recorded);
    await repository.close();

    await raw((database) async {
      for (final (table, where) in <(String, String)>[
        ('track_points', 'context_id IS NULL'),
        ('track_points', 'activity_readings_json IS NOT NULL'),
        ('track_points', 'capture_generation_id IS NOT NULL'),
        ('derived_geometry_points', '1'),
      ]) {
        expect(await database.query(table, where: where, limit: 1), isEmpty,
            reason: '$table $where');
      }
      expect(await database.rawQuery('PRAGMA foreign_key_check'), isEmpty);
    });

    // Nothing is done twice.
    repository = await open();
    expect(await repository.tracksAwaitingPacking(), isEmpty);
    await repository.close();
  });

  test('a phone that dies at any moment of the conversion loses nothing',
      () async {
    var repository = await open();
    await record(repository, 'route', 1500);
    await clean(repository, 'route');
    await repository.close();
    await raw(toOlderLayout);
    repository = await open();
    final expected = await storedValues(repository, 'route');
    await repository.close();

    // The files as they are after every statement: what a phone finds that
    // lost its power there.
    final moments = <String>[];
    late final StatementLog log;
    var copying = false;
    log = StatementLog(onStatement: () {
      if (!copying) return;
      final at = '${directory.path}/moment-${moments.length}.sqlite';
      for (final suffix in const <String>['', '-wal']) {
        final file = File('$path$suffix');
        if (file.existsSync()) file.copySync('$at$suffix');
      }
      moments.add(at);
    });
    repository = await open(factory: log.factory());
    copying = true;
    await packAll(repository);
    copying = false;
    await repository.close();
    expect(moments.length, greaterThan(20));

    for (final moment in moments) {
      final reopened = await open(at: moment);
      expect(await storedValues(reopened, 'route'), expected, reason: moment);
      await packAll(reopened);
      expect(await storedValues(reopened, 'route'), expected, reason: moment);
      await reopened.close();
      final database = await databaseFactoryFfi.openDatabase(moment);
      expect(
        (await database.rawQuery('PRAGMA integrity_check'))
            .single
            .values
            .single,
        'ok',
        reason: moment,
      );
      await database.close();
    }
  });

  test('a rolled-back batch leaves no context behind', () async {
    final repository = await open();
    await repository.createTrack(
      userId: 'user-1',
      organizationId: 'org-1',
      config: const TrackingConfig(),
      requestedTrackId: 'route',
    );
    await repository.markTrackActive('route');
    final fixes = phoneFixes('route', 4);
    PointWriteRequest request(LocationSample fix) => PointWriteRequest(
          trackId: 'route',
          sample: fix,
          activity: fix.capturedActivity!,
          motionState: MotionState.moving,
          accepted: true,
          qualityFlags: 0,
        );
    await expectLater(
      repository.ingestBatch((session) async {
        await session.append(request(fixes[0]), null, null);
        throw const FormatException('cut off');
      }),
      throwsFormatException,
    );
    for (final fix in fixes) {
      await repository.appendPoint(request(fix));
    }
    final points =
        (await repository.loadTrackBundle('route')).segments.single.points;
    expect(
      points.map((point) => point.captureGenerationId),
      fixes.map((fix) => fix.captureGenerationId),
    );
    await repository.close();
  });

  test('a route deleted and recorded again under its old name reads its own',
      () async {
    final repository = await open();
    await record(repository, 'route', 20);
    await repository.deleteTrack('route');
    await record(repository, 'route', 20, seed: 5);
    final fixes = phoneFixes('route', 20, seed: 5);
    final points =
        (await repository.loadTrackBundle('route')).segments.single.points;
    expect(points.map((point) => point.captureGenerationId).toSet(),
        <String?>{fixes.first.captureGenerationId});
    await repository.close();
    await raw((database) async {
      expect(await database.rawQuery('PRAGMA foreign_key_check'), isEmpty);
      final kept = await database.rawQuery(
        'SELECT COUNT(*) AS n FROM capture_contexts WHERE id NOT IN '
        '(SELECT context_id FROM track_points)',
      );
      expect(kept.single['n'], 0, reason: 'deleted with their route');
    });
  });

  for (final (detail, limit) in <(RouteRecordingDetail, int)>[
    (RouteRecordingDetail.clean, 1000),
    (RouteRecordingDetail.full, 1150),
  ]) {
    test('a point takes at most $limit bytes (${detail.name})', () async {
      Future<int> bytesPerPoint() async {
        final info = await File(path).stat();
        final rows = await raw(
          (database) =>
              database.rawQuery('SELECT COUNT(*) AS n FROM track_points'),
        );
        return (info.size / (rows.single['n']! as int)).round();
      }

      var repository = await open();
      repository.newRouteRecordingDetail = detail;
      await record(repository, 'route', 8000);
      await repository.compactCleanRoutes();
      await clean(repository, 'route');
      await repository.close();
      final recorded = await bytesPerPoint();

      await raw(toOlderLayout);
      await raw((database) => database.execute('VACUUM'));
      final older = await bytesPerPoint();
      repository = await open();
      await packAll(repository);
      await repository.close();
      final packed = await bytesPerPoint();
      // ignore: avoid_print
      print('Bytes per point (${detail.name}): $older before, $recorded '
          'recorded, $packed packed');
      expect(recorded, lessThanOrEqualTo(limit));
      expect(packed, lessThanOrEqualTo(limit));
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  test('an upgraded database gets the schema of a new one', () async {
    Future<Map<String, String>> schema(String at) async {
      final database = await databaseFactoryFfi.openDatabase(
        at,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      final rows = await database.rawQuery(
        "SELECT type, name, sql FROM sqlite_master "
        "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
      );
      await database.close();
      return <String, String>{
        for (final row in rows)
          '${row['type']}:${row['name']}': (row['sql'] as String? ?? '')
              .replaceAll(RegExp(r'\s+'), ' ')
              .trim(),
      };
    }

    final fresh = '${directory.path}/fresh.sqlite';
    await (await open(at: fresh)).close();
    var repository = await open();
    await record(repository, 'route', 50);
    await repository.close();
    await raw(toOlderLayout);
    await raw((database) async {
      // As schema 20 left it.
      for (final table in <String>[
        'capture_contexts',
        'track_point_readings',
        'derived_geometry_chunks',
      ]) {
        await database.execute('DROP TABLE $table');
      }
      for (final index in <String>[
        'idx_track_points_accepted',
        'idx_track_points_own_epoch',
        'idx_derived_points_segment_run_sequence',
      ]) {
        await database.execute('DROP INDEX $index');
      }
      for (final (index, on) in <(String, String)>[
        (
          'idx_track_points_segment_sequence',
          'track_points(segment_id, sequence)'
        ),
        (
          'idx_track_points_configuration_epoch',
          'track_points(configuration_epoch_id, sequence)'
        ),
        (
          'idx_track_points_track_accepted_sequence',
          'track_points(track_id, accepted, sequence)'
        ),
        (
          'idx_derived_geometry_points_run_segment_seq',
          'derived_geometry_points(run_id, segment_id, sequence)'
        ),
      ]) {
        await database.execute('CREATE INDEX $index ON $on');
      }
      await database.execute('ALTER TABLE track_points DROP COLUMN context_id');
      await database.execute('ALTER TABLE tracks DROP COLUMN points_packed_at');
      await database.setVersion(20);
    });

    repository = await open();
    expect(await storedValues(repository, 'route'), hasLength(50));
    await repository.close();
    expect(await schema(path), await schema(fresh));
    expect(await raw((database) => database.getVersion()), 21);
    // Reopening changes nothing.
    await (await open()).close();
    expect(await schema(path), await schema(fresh));
  });

  test('the reads recording depends on use an index', () async {
    await (await open()).close();
    await raw((database) async {
      Future<String> plan(String sql, List<Object?> arguments) async =>
          (await database.rawQuery('EXPLAIN QUERY PLAN $sql', arguments))
              .map((row) => row['detail'])
              .join(' ');
      for (final (sql, arguments, index) in <(String, List<Object?>, String)>[
        (
          'SELECT * FROM track_points WHERE track_id = ? AND accepted = 1 '
              'ORDER BY sequence DESC LIMIT 1',
          <Object?>['r'],
          'idx_track_points_accepted'
        ),
        (
          'SELECT * FROM track_points WHERE track_id = ? AND segment_id = ? '
              'AND accepted = 1 ORDER BY sequence DESC LIMIT 1',
          <Object?>['r', 's'],
          'idx_track_points'
        ),
        (
          'SELECT MAX(sequence) FROM track_points WHERE segment_id = ? '
              'AND accepted = 0',
          <Object?>['s'],
          'idx_track_points_segment_accepted_sequence'
        ),
        (
          'SELECT 1 FROM derived_geometry_points WHERE segment_id = ?',
          <Object?>['s'],
          'idx_derived_points_segment_run_sequence'
        ),
        (
          'SELECT 1 FROM track_points WHERE configuration_epoch_id = ?',
          <Object?>['e'],
          'idx_track_points_own_epoch'
        ),
        (
          'SELECT 1 FROM capture_contexts WHERE track_id = ?',
          <Object?>['r'],
          'idx_capture_contexts_copy'
        ),
      ]) {
        final chosen = await plan(sql, arguments);
        expect(chosen, contains(index), reason: sql);
        expect(chosen, isNot(contains('TEMP B-TREE')), reason: sql);
      }
    });
  });

  group('packed paths', () {
    test('keep every sequence and coordinates to 0.1 mm', () {
      final random = math.Random(3);
      for (var round = 0; round < 50; round += 1) {
        var sequence = 0;
        final fixes = <DerivedPathFix>[
          for (var i = 0; i < 1 + random.nextInt(400); i += 1)
            (
              sequence: sequence += 1 + random.nextInt(round.isEven ? 2 : 5000),
              latitude: random.nextDouble() * 180 - 90,
              longitude: random.nextDouble() * 360 - 180,
            ),
        ];
        final decoded = DerivedPathCodec.decode(DerivedPathCodec.encode(fixes));
        expect(decoded.length, fixes.length);
        for (final (index, fix) in fixes.indexed) {
          expect(decoded[index].sequence, fix.sequence);
          expect(decoded[index].latitude, closeTo(fix.latitude!, 6e-10));
          expect(decoded[index].longitude, closeTo(fix.longitude!, 6e-10));
        }
      }
    });

    test('refuse anything else', () {
      expect(
          () => DerivedPathCodec.decode(Uint8List(0)), throwsFormatException);
      expect(
        () => DerivedPathCodec.decode(Uint8List.fromList(<int>[9, 1])),
        throwsFormatException,
      );
      expect(
        () => DerivedPathCodec.decode(Uint8List.fromList(<int>[2, 0x80])),
        throwsFormatException,
      );
    });
  });
}
