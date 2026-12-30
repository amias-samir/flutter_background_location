import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/export/export_files.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'native_session_fake.dart';
import 'phone_lab.dart' show LabUploader;
import 'point_layout_support.dart';

const _anna = TrackingOwner(userId: 'anna-0001', organizationId: 'org');
const _ben = TrackingOwner(userId: 'ben-0002', organizationId: 'org');

final class _Folders extends PathProviderPlatform {
  _Folders(this.root);

  final Directory root;

  @override
  Future<String?> getTemporaryPath() async => path.join(root.path, 'cache');

  @override
  Future<String?> getDownloadsPath() async => root.path;

  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
}

final class _RefusingUploader implements TrackUploader {
  @override
  Future<TrackUploadAcknowledgement> uploadPoints(TrackUploadBatch batch) =>
      throw const HttpException('PRIVATE server');

  @override
  Future<void> completeTrack(Track track) async {}
}

final class _RefusingTripUploader implements TripCompletionUploader {
  @override
  Future<void> uploadTripCompletion({
    required Trip trip,
    required int lifecycleRevision,
    required String idempotencyKey,
  }) =>
      throw const HttpException('PRIVATE server');
}

// What the routes take up, deleting old ones, and erasing one person.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late FakeNativeDevice device;
  late DateTime now;
  late String database;
  late SqliteTrackRepository repository;
  TrackingTripController? open;

  setUp(() async {
    sqfliteFfiInit();
    root = await Directory.systemTemp.createTemp('fbl-storage-');
    final folders = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Folders(root);
    addTearDown(() => PathProviderPlatform.instance = folders);
    device = FakeNativeDevice();
    now = DateTime.utc(2026, 7, 20, 8);
    database = path.join(root.path, 'route.sqlite');
    open = null;
  });
  tearDown(() async {
    await open?.dispose();
    await root.delete(recursive: true);
  });

  Future<TrackingTripController> start({
    TrackingOwner owner = _anna,
    TrackUploader? uploader,
    TrackingConfiguration configuration = const TrackingConfiguration(),
  }) async {
    await open?.dispose();
    return open = await TrackingClient.openWithTrips(
      owner: owner,
      configuration: configuration,
      uploader: uploader,
      repository: repository = SqliteTrackRepository(
        path: database,
        databaseFactoryOverride: databaseFactoryFfi,
        clock: () => now,
        singleInstance: false,
      ),
      trackerAdapter: LeasedFakeTracker(device),
      exportFileWriter: FileSystemExportWriter(
        path.join(root.path, 'flutter_background_location'),
      ),
      clock: () => now,
    );
  }

  Future<void> until(Future<bool> Function() condition) async {
    for (var attempt = 0; attempt < 1000; attempt += 1) {
      if (await condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('Condition was not reached.');
  }

  final positions = <TrackingOwner, List<double>>{};
  var place = 0;
  Future<void> walk(int fixes) async {
    final tracking = open!;
    final trackId = tracking.currentSession.currentTrack!.id;
    final before =
        (await tracking.getTrack(trackId))!.acceptedPointCount + fixes;
    for (var i = 0; i < fixes; i += 1) {
      now = now.add(const Duration(seconds: 5));
      final latitude = 27.7 + (place += 1) * 0.0001;
      (positions[tracking.currentOwner] ??= <double>[]).add(latitude);
      device.recordFix(now, latitude: latitude);
    }
    await until(
      () async =>
          (await tracking.getTrack(trackId))!.acceptedPointCount == before,
    );
  }

  Future<String> route({int fixes = 20}) async {
    final tracking = open!;
    final trackId = (await tracking.startNewTrack(
      TrackStartRequest(owner: tracking.currentOwner),
    ))
        .trackId;
    await walk(fixes);
    await tracking.completeCurrentTrack();
    return trackId;
  }

  Future<String> twoDays({bool finish = true}) async {
    final tracking = open!;
    final tripId = (await tracking.startTrip(const TripStartRequest())).trip.id;
    await walk(20);
    await tracking.endCurrentDay();
    now = now.add(const Duration(hours: 12));
    await tracking.continueTrip(tripId);
    await walk(20);
    if (finish) await tracking.completeTrip(tripId);
    return tripId;
  }

  /// Every file the package wrote that still has [texts] or a position of
  /// [owner] in it.
  List<String> tracesOf(TrackingOwner owner, Iterable<String> texts) {
    final wanted = <String>[
      for (final text in <String>[owner.userId, ...texts]) text,
      for (final latitude in positions[owner] ?? const <double>[]) ...<String>[
        latin1.decode(
          (ByteData(8)..setFloat64(0, latitude)).buffer.asUint8List(),
        ),
        latitude.toStringAsFixed(6),
      ],
    ];
    return <String>[
      for (final file in root.listSync(recursive: true).whereType<File>())
        if (latin1.decode(file.readAsBytesSync()) case final bytes)
          for (final text in wanted)
            if (bytes.contains(text))
              '${path.basename(file.path)}: '
                  '${texts.contains(text) ? text : 'a position or the owner'}',
    ];
  }

  Future<Map<String, String>> rows() async {
    final reader = await databaseFactoryFfi.openDatabase(
      database,
      options: OpenDatabaseOptions(singleInstance: false, readOnly: true),
    );
    try {
      return <String, String>{
        for (final table in await reader.rawQuery(
          "SELECT name FROM sqlite_master WHERE type = 'table'",
        ))
          '${table['name']}':
              '${await reader.rawQuery('SELECT * FROM ${table['name']}')}',
      };
    } finally {
      await reader.close();
    }
  }

  test('the days of a support report are of the account that asks', () async {
    int day() => now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
    Future<List<int?>> days() async => <int?>[
          for (final counted
              in (await open!.diagnostics.createSupportReport()).recordingDays)
            counted['epochDay'],
        ];

    await start();
    await route();
    final annas = day();
    now = now.add(const Duration(days: 1));
    await start(owner: _ben);
    await route();
    final bens = day();
    // A day on which both recorded says something about either.
    now = now.add(const Duration(days: 1));
    await route();
    await start();
    await route();
    expect(device.recordingDays, hasLength(3));

    expect(await days(), <int>[annas]);
    await start(owner: _ben);
    expect(await days(), <int>[bens]);

    // The phone counts for everybody together, so the days go with whoever
    // erases everything.
    await open!.storage.eraseEverything(confirmed: true);
    expect(device.recordingDays, isEmpty);
    await start();
    expect(await days(), isEmpty);
  });

  test('a route that was left open counts for the days it recorded on',
      () async {
    await start(owner: _ben);
    await open!.startNewTrack(const TrackStartRequest(owner: _ben));
    await walk(5);
    await open!.pauseCurrentTrack();

    // Ben never ends it. Anna records the day after.
    now = now.add(const Duration(days: 1));
    await start();
    await route();
    final annas = now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
    expect(device.recordingDays, hasLength(2));
    expect(
      <Object?>[
        for (final counted
            in (await open!.diagnostics.createSupportReport()).recordingDays)
          counted['epochDay'],
      ],
      <int>[annas],
    );
  });

  test('a support report without the routes lists no day', () async {
    await start();
    await route();
    expect(
      (await open!.diagnostics.createSupportReport()).recordingDays,
      hasLength(1),
    );

    // As while a damaged database is being replaced.
    await repository.close();
    final report = await open!.diagnostics.createSupportReport();
    expect(report.recordingDays, isEmpty);
    expect(device.recordingDays, hasLength(1));
    open = null;
  });

  test('erasing a person leaves no trace in any file', () async {
    positions.clear();
    await start(owner: _ben);
    final bens = await route();
    final bensExport = await open!.exportTrack(
      trackId: bens,
      format: TrackExportFormat.gpx,
    );
    await until(
      () async => !(await open!.summaries.routeSummary(bens)).isPending,
    );
    await open!.dispose();
    open = null;
    final before = await rows();

    final anna = await start(uploader: _RefusingUploader());
    final trip = await twoDays();
    final single = await route();
    final ids = <String>[
      trip,
      single,
      ...(await anna.loadTripBundle(trip)).legs.map((leg) => leg.trackId),
    ];
    // Cleaned views, exports of every kind, a copy to share.
    await anna.maps.loadTrackMap(single);
    await anna.exportTrack(trackId: single, format: TrackExportFormat.gpx);
    await anna.exportTrip(tripId: trip, format: TrackExportFormat.kml);
    await (await anna.exports.exportTrackV2(
      TrackExportRequest(trackId: single, format: TrackExportFormat.geoJson),
    ))
        .result;
    await anna.exportFiles.prepareTrackForSharing(
      trackId: single,
      format: TrackExportFormat.gpx,
    );
    ids.add(
      (await anna.startNewTrack(const TrackStartRequest(owner: _anna))).trackId,
    );
    await walk(20);
    // Fixes on their way, and a damaged database from earlier.
    device.recordFix(now = now.add(const Duration(seconds: 5)), latitude: 28);
    positions[_anna]!.add(28);
    File(database).copySync('$database.damaged');
    expect(tracesOf(_anna, ids), isNotEmpty);

    final report = await anna.storage.eraseEverything(confirmed: true);

    expect(report.status, 'completed',
        reason: '${<String>[
          for (final part in report.artifacts)
            '${part.artifact}: ${part.status} ${part.code}',
        ]}');
    expect(tracesOf(_anna, ids), isEmpty);
    expect(device.journal, isEmpty);
    // Nor does the phone itself name one of the routes, or say when it
    // recorded.
    expect(device.namedRoutes.intersection(ids.toSet()), isEmpty);
    expect(device.recordingDays, isEmpty);
    expect(File('$database.damaged').existsSync(), isFalse);
    expect(anna.currentSession.currentTrack, isNull);
    expect(anna.currentSession.lastAcceptedAt, isNull);
    expect(anna.currentSession.allowedActions.canStartNew, isTrue);
    expect(
      (await anna.listTripPage(const TripQuery(owner: _anna))).items,
      isEmpty,
    );

    // Ben has what he had.
    expect(File(bensExport.path).existsSync(), isTrue);
    await anna.dispose();
    open = null;
    final after = await rows();
    for (final MapEntry(key: table, value: content) in before.entries) {
      // Written at every opening; and the last number SQLite gave away.
      if (table == 'tracking_health_events' || table == 'sqlite_sequence') {
        continue;
      }
      expect(after[table], content, reason: table);
    }

    // She can start again.
    await start();
    expect(await route(), isNotEmpty);
  });

  test('erasing works while another person records, and leaves it alone',
      () async {
    positions.clear();
    await start();
    final annas = await route();
    await start(owner: _ben);
    final bens = (await open!.startNewTrack(
      const TrackStartRequest(owner: _ben),
    ))
        .trackId;
    await walk(5);
    // The app is killed and opened by Anna.
    device.killProcess();
    open = null;
    device.restartService();
    await start();
    expect(open!.currentSession.blockerCode, 'owner_scope_conflict');
    final report = await open!.storage.eraseEverything(confirmed: true);
    expect(report.status, 'completed');
    expect(tracesOf(_anna, <String>[annas]), isEmpty);
    expect(device.isTracking, isTrue);
    device.killProcess();
    open = null;
    device.restartService();
    await start(owner: _ben);
    expect(open!.currentSession.currentTrack?.id, bens);
    await walk(5);
    await open!.completeCurrentTrack();
    expect((await open!.getTrack(bens))!.acceptedPointCount, 10);
  });

  test('erasing one route leaves none of its positions', () async {
    positions.clear();
    await start(owner: _ben);
    final kept = await route();
    await start();
    final erased = await route();
    await until(
      () async => !(await open!.summaries.routeSummary(erased)).isPending,
    );
    final report = await open!.privacy.eraseTrackEverywhere(
      EraseTrackRequest(trackId: erased, confirmed: true),
    );
    expect(report.status, 'completed');
    expect(
      tracesOf(_anna, <String>[erased])
          .where((trace) => !trace.endsWith('the owner')),
      isEmpty,
    );
    expect(tracesOf(_anna, <String>[erased]), isEmpty);
    await start(owner: _ben);
    expect((await open!.getTrack(kept))!.acceptedPointCount, 20);
  });

  test('erasing ends the exports that run, and leaves no file of others',
      () async {
    positions.clear();
    final anna = await start();
    final id = await route(fixes: 400);
    // What an export of a killed app left a minute ago.
    final folder =
        Directory(path.join(root.path, 'flutter_background_location'))
          ..createSync();
    File(path.join(
      folder.path,
      'route.gpx.3f2b8c1e-1111-4222-8333-0123456789ab.tmp',
    )).writeAsStringSync(positions[_anna]!.last.toStringAsFixed(6));
    expect(tracesOf(_anna, <String>[id]).join(), contains('.tmp'));

    final outcomes = <Future<Object>>[
      anna
          .exportTrack(trackId: id, format: TrackExportFormat.gpx)
          .then<Object>((result) => result, onError: (Object error) => error),
      anna.exports
          .exportTrackV2(
            TrackExportRequest(trackId: id, format: TrackExportFormat.geoJson),
          )
          .then((operation) => operation.result)
          .then<Object>((result) => result, onError: (Object error) => error),
    ];
    for (var turn = 0; turn < 10; turn += 1) {
      await Future<void>.delayed(Duration.zero);
    }
    final erasing = anna.storage.eraseEverything(confirmed: true);
    // Whether these end as a file or an error depends on the moment.
    for (var turn = 0; turn < 40; turn += 1) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      outcomes.add(
        anna
            .exportTrack(trackId: id, format: TrackExportFormat.kml)
            .then<Object>((result) => result, onError: (Object error) => error),
      );
    }

    expect((await erasing).status, 'completed');
    final ended = await Future.wait(outcomes);
    expect(ended.last, isA<TrackingOwnershipException>());
    expect(folder.listSync(), isEmpty);
    expect(tracesOf(_anna, <String>[id]), isEmpty);
  });

  test('an export that cannot be deleted goes with the next erase', () async {
    positions.clear();
    final anna = await start();
    final id = await route();
    await anna.exportTrack(trackId: id, format: TrackExportFormat.gpx);
    await (await anna.exports.exportTrackV2(
      TrackExportRequest(trackId: id, format: TrackExportFormat.geoJson),
    ))
        .result;
    final folder = path.join(root.path, 'flutter_background_location');
    Process.runSync('chmod', <String>['500', folder]);
    addTearDown(() => Process.runSync('chmod', <String>['700', folder]));

    final first = await anna.storage.eraseEverything(confirmed: true);
    expect(first.status, 'partial');
    expect(await anna.getTrack(id), isNull);
    expect(Directory(folder).listSync(), hasLength(2));

    Process.runSync('chmod', <String>['700', folder]);
    final second = await anna.storage.eraseEverything(confirmed: true);
    expect(second.status, 'completed');
    expect(Directory(folder).listSync(), isEmpty);
    expect(tracesOf(_anna, <String>[id]), isEmpty);
  });

  test('a route that is not all there yet is kept, and nothing leaves of it',
      () async {
    final uploader = LabUploader();
    await start();
    // More than one step of the restore.
    final long = await route(fixes: 1300);
    await open!.dispose();
    open = null;
    final raw = await databaseFactoryFfi.openDatabase(
      database,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await raw.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
    await raw.rawQuery('PRAGMA journal_mode = DELETE');
    await raw.close();
    final damaged = '$database.damaged';
    File(database).renameSync(damaged);
    // Killed before its fixes are back, and then the file can't be read.
    final repository = SqliteTrackRepository(
      path: database,
      databaseFactoryOverride: databaseFactoryFfi,
      clock: () => now,
      singleInstance: false,
    );
    await repository.initialize();
    await repository.close();
    Process.runSync('chmod', <String>['000', damaged]);
    addTearDown(() => Process.runSync('chmod', <String>['600', damaged]));

    final anna = await start(uploader: uploader);
    final other = await route();
    // Other routes don't wait for it.
    await until(() async => uploader.completed.isNotEmpty);
    expect(uploader.completed, <String>[other]);
    for (final export in <Future<Object?> Function()>[
      () => anna.exportTrack(trackId: long, format: TrackExportFormat.gpx),
      () => anna.exports.exportTrackV2(
            TrackExportRequest(trackId: long, format: TrackExportFormat.gpx),
          ),
    ]) {
      await expectLater(
        export(),
        throwsA(
          isA<TrackingExportException>()
              .having((error) => error.code, 'code', 'routes_not_restored'),
        ),
      );
    }
    await anna.exportTrack(trackId: other, format: TrackExportFormat.gpx);
    now = now.add(const Duration(days: 1));
    final cleanup = await anna.storage.previewRoutesBefore(now);
    expect(
      <String, String?>{
        for (final item in cleanup.kept) item.trackIds.single: item.keptBecause,
      }[long],
      RouteKeptReasons.notUploaded,
    );
    Future<List<String>> issues() async => <String>[
          for (final issue
              in (await anna.diagnostics.createSupportReport()).health.issues)
            issue.code,
        ];
    expect(await issues(), contains('routes_not_restored'));

    Process.runSync('chmod', <String>['600', damaged]);
    final again = await start(uploader: uploader);
    await until(() async => uploader.completed.length == 2);
    expect(uploader.completed.last, long);
    final file =
        await again.exportTrack(trackId: long, format: TrackExportFormat.gpx);
    expect(
      '<trkpt'.allMatches(File(file.path).readAsStringSync()).length,
      1300,
    );
    expect(
      (await again.diagnostics.createSupportReport())
          .health
          .issues
          .map((issue) => issue.code),
      isNot(contains('routes_not_restored')),
    );
  });

  test('what was deleted from an older database is overwritten too', () async {
    const text = 'left in a free page';
    await start();
    final erased = await route();
    await open!.dispose();
    open = null;
    final raw = await databaseFactoryFfi.openDatabase(
      database,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await toOlderLayout(raw);
    await raw.rawQuery('PRAGMA secure_delete = OFF');
    await raw.execute('DROP TABLE storage_notes');
    await raw.execute('CREATE TABLE gone (value TEXT)');
    for (var i = 0; i < 200; i += 1) {
      await raw.insert('gone', <String, Object?>{'value': '$text $i ' * 20});
    }
    await raw.execute('DELETE FROM gone WHERE rowid % 7 > 0');
    await raw.setVersion(20);
    await raw.close();
    bool has() => latin1
        .decode(File(database).readAsBytesSync())
        .contains('$text 1 $text 1');
    expect(has(), isTrue);

    await start();
    expect(has(), isTrue);
    final report = await open!.privacy.eraseTrackEverywhere(
      EraseTrackRequest(trackId: erased, confirmed: true),
    );
    expect(report.status, 'completed');
    expect(has(), isFalse);
  });

  /// Changes the closed database directly.
  Future<void> inFile(Future<void> Function(Database raw) change) async {
    await open?.dispose();
    open = null;
    final raw = await databaseFactoryFfi.openDatabase(
      database,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await change(raw);
    await raw.close();
  }

  test('an upgrade removes the error texts older versions stored', () async {
    const text = 'PRIVATE user@example.com at 27.7';
    await start(uploader: _RefusingUploader());
    final waiting = await route();
    await until(
      () async => (await rows())['upload_outbox']!.contains('attempt_count: 1'),
    );
    late int events;
    await inFile((raw) async {
      await toOlderLayout(raw);
      await raw.rawUpdate('UPDATE upload_outbox SET last_error = ?', [text]);
      await raw.rawUpdate('UPDATE track_points SET last_sync_error = ?', [
        text,
      ]);
      for (final key in const <String>['error', 'message', 'cause']) {
        await raw.insert('tracking_health_events', <String, Object?>{
          'id': 'old-$key',
          'track_id': waiting,
          'type': 'native_error',
          'occurred_at': now.toIso8601String(),
          'details_json': '{"$key":"${key == 'cause' ? 'known' : text}"}',
        });
      }
      events = (await raw.query('tracking_health_events')).length;
      await raw.setVersion(20);
    });
    expect((await rows()).values.join(), contains('PRIVATE'));

    await start();
    final after = await rows();
    expect(after.values.join(), isNot(contains('PRIVATE')));
    // The events stay, and so do details without a text.
    expect('details_json: '.allMatches(after['tracking_health_events']!).length,
        events);
    expect(after['tracking_health_events'], contains('{"cause":"known"}'));
    expect((await open!.getTrack(waiting))!.acceptedPointCount, 20);
  });

  test('cleaned views nobody finished are removed', () async {
    await start();
    final id = await route();
    await open!.summaries.currentCleanedGeometry(id);
    late Map<String, Object?> done;
    await inFile((raw) async {
      done = (await raw.query('derived_geometry_runs')).single;
      final points = await raw.query(
        'track_points',
        where: 'track_id = ?',
        whereArgs: <Object?>[id],
        limit: 5,
      );
      for (final (name, status, age) in const <(String, String, Duration)>[
        ('abandoned', 'processing', Duration(hours: 2)),
        ('going', 'processing', Duration(minutes: 5)),
        ('failed', 'failed', Duration(hours: 2)),
      ]) {
        await raw.insert('derived_geometry_runs', <String, Object?>{
          ...done,
          'id': name,
          'status': status,
          'created_at': now.subtract(age).toIso8601String(),
          'algorithm': 'test_$name',
        });
        for (final point in points) {
          await raw.insert('derived_geometry_points', <String, Object?>{
            'run_id': name,
            'source_point_id': point['id'],
            'segment_id': point['segment_id'],
            'sequence': point['sequence'],
            'latitude': point['latitude'],
            'longitude': point['longitude'],
          });
        }
      }
    });
    await start();
    await inFile((raw) async {
      expect(
        (await raw.query('derived_geometry_runs')).map((run) => run['id']),
        unorderedEquals(<Object?>[done['id'], 'going', 'failed']),
      );
      expect(
        (await raw.query('derived_geometry_points'))
            .map((point) => point['run_id'])
            .toSet(),
        <String>{'going'},
      );
    });
  });

  test('an erase the phone cuts off is finished at the next opening', () async {
    await start();
    await route();
    await open!.dispose();
    open = null;
    final raw = await databaseFactoryFfi.openDatabase(
      database,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await raw.insert('storage_notes', <String, Object?>{'name': 'traces_left'});
    await raw.close();
    await File('$database.damaged').writeAsBytes(List<int>.filled(5000, 7));
    await start();
    await until(() async => !File('$database.damaged').existsSync());
    await until(() async => (await rows())['storage_notes'] == '[]');
  });

  test('old routes are deleted, and those still needed are listed', () async {
    final uploader = LabUploader();
    await start(uploader: uploader);
    Future<void> uploaded(int routes) =>
        until(() async => uploader.completed.length == routes);
    final old = await route();
    final oldTrip = await twoDays();
    final exported = await route();
    await uploaded(4);
    await (await open!.exports.exportTrackV2(
      TrackExportRequest(trackId: exported, format: TrackExportFormat.gpx),
    ))
        .result;
    final going = await twoDays(finish: false);
    await open!.endCurrentDay();
    await uploaded(6);
    await start(uploader: _RefusingUploader());
    final waiting = await twoDays();
    now = now.add(const Duration(days: 1));
    final limit = now;
    await start(uploader: _RefusingUploader());
    final young = await route();

    final storage = open!.storage;
    final preview = await storage.previewRoutesBefore(limit);
    final reasons = <String, String?>{
      going: RouteKeptReasons.notEnded,
      exported: RouteKeptReasons.hasExports,
      waiting: RouteKeptReasons.notUploaded,
    };
    Map<String, String?> kept(RouteCleanup cleanup) => <String, String?>{
          for (final item in cleanup.kept) item.trip.id: item.keptBecause,
        };
    expect(preview.deleted, isFalse);
    expect(preview.routes.map((item) => item.trip.id), <String>[old, oldTrip]);
    expect(preview.routes.last.trackIds, hasLength(2));
    expect(kept(preview), reasons);
    await expectLater(
      storage.deleteRoutesBefore(limit),
      throwsA(isA<TrackingConflictException>()
          .having((e) => e.code, 'code', 'destructive_action_not_confirmed')),
    );
    expect(await open!.getTrack(old), isNotNull);

    final events = <TrackHistoryEvent>[];
    open!.trackHistoryEvents.listen(events.add);
    final done = await storage.deleteRoutesBefore(limit, confirmed: true);
    expect(done.deleted, isTrue);
    expect(done.routes.map((item) => item.trip.id), <String>[old, oldTrip]);
    expect(kept(done), reasons);
    expect(
      (await open!.listTripPage(const TripQuery(owner: _anna)))
          .items
          .map((trip) => trip.id),
      unorderedEquals(<String>[going, exported, waiting, young]),
    );
    expect(
      events.where((event) => event.kind == TrackHistoryChangeKind.deleted),
      hasLength(1),
    );

    // Without an uploader nothing waits for an upload.
    await start();
    Future<String?> reasonNow() async =>
        (await open!.storage.previewRoutesBefore(limit))
            .kept
            .where((item) => item.trip.id == waiting)
            .firstOrNull
            ?.keptBecause;
    expect(await reasonNow(), isNull);

    // An app that sends whole Trips has to send this one first.
    final repository = SqliteTrackRepository(
      path: database,
      databaseFactoryOverride: databaseFactoryFfi,
      clock: () => now,
      singleInstance: false,
    );
    await repository.initialize();
    await expectLater(
      TripCompletionUploadService(
        repository: repository,
        owner: _anna,
        uploader: _RefusingTripUploader(),
        clock: () => now,
      ).tryDrain(),
      throwsA(isA<HttpException>()),
    );
    await repository.close();
    expect(await reasonNow(), RouteKeptReasons.notUploaded);
  });

  test('keeping only the latest route waits for the upload', () async {
    const configuration = TrackingConfiguration(
      recordRetentionPolicy: TrackRecordRetentionPolicy.keepLatestOnly,
    );
    await start(uploader: _RefusingUploader(), configuration: configuration);
    final waiting = await route();
    await route();
    expect(await open!.getTrack(waiting), isNotNull);
    final uploader = LabUploader();
    await start(uploader: uploader, configuration: configuration);
    now = now.add(const Duration(minutes: 20));
    await start(uploader: uploader, configuration: configuration);
    await until(() async => uploader.completed.length == 2);
    final latest = await route();
    expect(await open!.getTrack(waiting), isNull);
    expect(await open!.getTrack(latest), isNotNull);
  });

  test('the health report names a full phone, large files, failing uploads',
      () async {
    await start(
      uploader: _RefusingUploader(),
      configuration: const TrackingConfiguration(storageWarningBytes: 1),
    );
    final trackId = await route();
    device.freeBytes = 50 * 1024 * 1024;
    device.exportBytes = 1234;
    final use = await open!.storage.storageUse();
    expect(use.databaseBytes, greaterThan(100000));
    expect(use.damagedCopyBytes, 0);
    expect(use.exportBytes, 1234);
    expect(use.freeBytes, 50 * 1024 * 1024);
    expect(use.totalBytes, use.databaseBytes + 1234);

    await until(() async => (await rows())['upload_outbox'] != '[]');
    await open!.dispose();
    final raw = await databaseFactoryFfi.openDatabase(
      database,
      options: OpenDatabaseOptions(singleInstance: false),
    );
    await raw.update('upload_outbox', <String, Object?>{'attempt_count': 12});
    await raw.close();
    open = null;
    await start(
      uploader: _RefusingUploader(),
      configuration: const TrackingConfiguration(storageWarningBytes: 1),
    );
    final report = await open!.diagnostics.createSupportReport();
    expect(
      report.health.issues.map((issue) => issue.code),
      containsAll(<String>[
        'device_storage_low',
        'route_storage_large',
        'uploads_failing',
      ]),
    );
    expect(report.health.healthy, isTrue);
    // Apple: nothing about the free space may leave the phone.
    final sent = jsonEncode(report.toRedactedMap());
    expect(sent, contains('uploads_failing'));
    expect(sent, isNot(contains('device_storage_low')));
    expect(sent, isNot(contains(trackId)));

    device.freeBytes = null;
    expect((await open!.storage.storageUse()).freeBytes, isNull);
  });

  test('unfinished exports of a killed app are removed after a day', () async {
    final folder = Directory(path.join(root.path, 'exports'))..createSync();
    File file(String name, {required int hours}) =>
        File(path.join(folder.path, name))
          ..writeAsStringSync('x')
          ..setLastModifiedSync(
            DateTime.now().subtract(Duration(hours: hours)),
          );
    const id = '0b0e0f6a-5d0c-4b7e-9d9b-0a1b2c3d4e5f';
    final left = file('route.gpx.$id.tmp', hours: 30);
    final running = file('other.gpx.$id.tmp', hours: 1);
    final foreign = file('notes.tmp', hours: 30);
    await deleteUnfinishedExports(folder);
    expect(left.existsSync(), isFalse);
    expect(running.existsSync(), isTrue);
    expect(foreign.existsSync(), isTrue);
  });
}
