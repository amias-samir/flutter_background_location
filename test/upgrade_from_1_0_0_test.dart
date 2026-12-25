import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/route_detail_service.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// The database in the fixture was written by the published 1.0.0 code
// (schema 14, commit b425b59) with synthetic coordinates:
// fixtures/databases/make_v1_0_0_schema14.dart.txt. It holds a finished
// two-day Trip whose first day has a pause and an eight-minute stay, a route
// still recording, and one finished and one interrupted export.

const _dayOne = 'v1-trip';
const _open = 'v1-open';
const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

void main() {
  sqfliteFfiInit();

  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('fbl-upgrade-');
    path = '${directory.path}/route.sqlite';
    File(path).writeAsBytesSync(
      gzip.decode(
        File('test/fixtures/databases/v1_0_0_schema14.sqlite.gz')
            .readAsBytesSync(),
      ),
    );
  });
  tearDown(() => directory.delete(recursive: true));

  Future<T> raw<T>(Future<T> Function(Database database) use,
      {String? at}) async {
    final database = await databaseFactoryFfi.openDatabase(
      at ?? path,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    try {
      return await use(database);
    } finally {
      await database.close();
    }
  }

  Future<SqliteTrackRepository> open({String? at}) async {
    final repository = SqliteTrackRepository(
      path: at ?? path,
      databaseFactoryOverride: databaseFactoryFfi,
      clock: () => DateTime.utc(2026, 9, 3),
      singleInstance: false,
    );
    await repository.initialize();
    return repository;
  }

  /// What 1.0.0 stored about every fix and route.
  Future<List<String>> recorded() => raw((database) async {
        final points = await database.rawQuery(
          'SELECT id, track_id, segment_id, sequence, latitude, longitude, '
          'captured_at, accepted, rejection_reason, quality_flags '
          'FROM track_points ORDER BY track_id, sequence',
        );
        final tracks = await database.rawQuery(
          'SELECT id, status, started_at, ended_at, accepted_point_count, '
          'rejected_point_count, segment_count, total_distance_m '
          'FROM tracks ORDER BY id',
        );
        return <String>[for (final row in points.followedBy(tracks)) '$row'];
      });

  /// Tables with their columns, and every named index and trigger.
  Future<Map<String, Object?>> schema({String? at}) => raw(
        at: at,
        (database) async {
          final objects = await database.rawQuery(
            "SELECT type, name FROM sqlite_master "
            "WHERE name NOT LIKE 'sqlite_%' ORDER BY type, name",
          );
          return <String, Object?>{
            for (final object in objects)
              '${object['type']}:${object['name']}': object['type'] == 'table'
                  ? <String>{
                      for (final column in await database
                          .rawQuery('PRAGMA table_info(${object['name']})'))
                        '${column['name']}',
                    }
                  : null,
          };
        },
      );

  test('every fix and route of 1.0.0 is kept exactly as recorded', () async {
    final before = await recorded();
    final repository = await open();
    await repository.backgroundSummaryRefresh;
    await repository.close();
    expect(await recorded(), before);
    expect(
      await raw((database) => database.rawQuery('PRAGMA user_version')),
      <Map<String, Object?>>[
        <String, Object?>{'user_version': 20},
      ],
    );
  });

  test('the upgraded schema is the fresh one, and reopening keeps it',
      () async {
    await (await open()).close();
    final upgraded = await schema();
    final fresh = '${directory.path}/fresh.sqlite';
    await (await open(at: fresh)).close();
    expect(upgraded, await schema(at: fresh));

    await (await open()).close();
    expect(await schema(), upgraded);
  });

  test('a Trip whose route 1.0.0 aborted no longer counts as active', () async {
    // What aborting did in 1.0.0: the route failed, its Trip stayed active.
    await raw((database) async {
      await database.execute(
        "UPDATE tracks SET status = 'failed', "
        "terminal_reason_code = 'cancelled_by_host' WHERE id = '$_open'",
      );
    });
    final repository = await open();
    final trips = await repository.listTripPage(
      TripQuery(owner: _owner, statuses: const {TripStatus.active}),
    );
    expect(trips.items, isEmpty);
    expect(
      (await repository.getTripForOwner(_owner, _open))!.status,
      TripStatus.failed,
    );
    await repository.deleteTripForOwner(_owner, _open);
    await repository.close();
  });

  test('finished routes get their details after the open', () async {
    final repository = await open();
    final details = RouteDetailService(repository);
    await details.backfillReviews();
    await details.backfillStops();

    final summary = (await repository.routeSummary(_dayOne))!;
    expect(summary.stopCount, 1, reason: 'the eight-minute stay');
    expect(
      summary.stopped,
      allOf(
        greaterThan(const Duration(minutes: 7)),
        // Without readings, a minute of steady progress ends a stop.
        lessThan(const Duration(minutes: 10)),
      ),
    );
    final track = (await repository.getTrack(_dayOne))!;
    expect(summary.distanceMeters, track.totalDistanceMeters);

    final trip = (await repository.tripSummary(_dayOne))!;
    expect(trip.legCount, 2);
    expect(trip.stopCount, 1);

    final exports = await repository.listManagedExports(
      owner: _owner,
      trackId: _dayOne,
    );
    expect(exports.single.state, ManagedExportState.committed);
    await repository.close();
  });

  test('the route still recording goes on and completes', () async {
    final repository = await open();
    final before = (await repository.findActiveTrack())!;
    expect(before.id, _open);
    final last = (await repository.findLastAcceptedPoint(_open))!;
    await repository.appendPoint(
      PointWriteRequest(
        trackId: _open,
        sample: LocationSample(
          latitude: last.latitude + 0.0001,
          longitude: last.longitude,
          horizontalAccuracy: 6,
          capturedAt: last.capturedAt.add(const Duration(seconds: 10)),
        ),
        activity: ActivitySnapshot(
          type: TrackingActivityType.walking,
          confidence: 90,
          recordedAt: last.capturedAt,
        ),
        motionState: MotionState.moving,
        accepted: true,
        qualityFlags: TrackPointQualityFlag.none,
      ),
    );
    await repository.completeTrack(_open, reason: 'finished');
    final after = (await repository.getTrack(_open))!;
    expect(after.status, TrackStatus.completed);
    expect(after.acceptedPointCount, before.acceptedPointCount + 1);
    expect(after.totalDistanceMeters, greaterThan(before.totalDistanceMeters));
    await repository.close();
  });
}
