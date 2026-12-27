import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'point_layout_support.dart';
import 'statement_log.dart';

// A route database with damaged pages: native code sets it aside, and what
// SQLite can still read moves to the new one.

const _pageSize = 4096;

void main() {
  setUpAll(sqfliteFfiInit);

  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('fbl-damaged-');
    path = '${directory.path}/route.sqlite';
  });
  tearDown(() => directory.delete(recursive: true));

  var ids = 0;
  Future<SqliteTrackRepository> open({
    String? at,
    DatabaseFactory? factory,
  }) async {
    final repository = SqliteTrackRepository(
      path: at ?? path,
      databaseFactoryOverride: factory ?? databaseFactoryFfi,
      clock: () => layoutStart.add(const Duration(hours: 9)),
      idGenerator: () => 'id-${ids++}',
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
    bool finish = true,
    int seed = 1,
    String userId = 'user-1',
  }) async {
    await repository.createTrack(
      userId: userId,
      organizationId: 'org-1',
      config: const TrackingConfig(),
      requestedTrackId: trackId,
    );
    await repository.markTrackActive(trackId);
    await storeFixes(
      repository,
      trackId,
      phoneFixes(trackId, fixes, seed: seed),
    );
    if (finish) await repository.completeTrack(trackId, reason: 'done');
  }

  /// Folds the log into the file, as native code does before it renames it.
  Future<void> settle() => raw((database) async {
        await database.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)');
        await database.rawQuery('PRAGMA journal_mode = DELETE');
      });

  /// Overwrites [count] pages, never the first one, and returns whether
  /// SQLite's quick check notices.
  Future<bool> damagePages(
    int count,
    math.Random random, {
    int? page,
  }) async {
    final file = await File(path).open(mode: FileMode.append);
    final pages = await file.length() ~/ _pageSize;
    for (var i = 0; i < count; i += 1) {
      await file.setPosition(
        (page == null ? 1 + random.nextInt(pages - 1) : page - 1) * _pageSize,
      );
      await file.writeFrom(<int>[
        for (var byte = 0; byte < _pageSize; byte += 1) random.nextInt(256),
      ]);
    }
    await file.close();
    return raw((database) async {
      try {
        final answer = await database.rawQuery('PRAGMA quick_check(1)');
        return answer.single.values.single != 'ok';
      } on DatabaseException {
        return true;
      }
    });
  }

  /// As native code does, which keeps the copy from before.
  Future<void> setAside() async {
    if (File('$path.damaged').existsSync()) {
      await File('$path.damaged').rename('$path.damaged-older');
    }
    await File(path).rename('$path.damaged');
    for (final suffix in const <String>['-wal', '-shm', '-journal']) {
      final file = File('$path$suffix');
      if (file.existsSync()) file.deleteSync();
    }
  }

  Future<Map<String, String>> valuesBySequence(
    SqliteTrackRepository repository,
    String trackId, {
    bool readings = true,
  }) async =>
      <String, String>{
        for (final segment
            in (await repository.loadTrackBundle(trackId)).segments)
          for (final point in segment.points)
            '$trackId ${point.sequence}': valuesOf(point, readings: readings),
      };

  test('12 damaged pages cost only the fixes on them', () async {
    var repository = await open();
    await record(repository, 'long', 5000);
    await record(repository, 'short', 700, seed: 2);
    await record(repository, 'open', 700, finish: false, seed: 3);
    // The activity readings of a fix lie on other pages than the fix.
    final before = <String, String>{
      for (final trackId in const <String>['long', 'short', 'open'])
        ...await valuesBySequence(repository, trackId, readings: false),
    };
    await repository.close();
    await settle();
    final healthy = await File(path).readAsBytes();

    var lost = 0;
    var worst = 0;
    const rounds = 5;
    for (var seed = 0; seed < rounds; seed += 1) {
      for (final file in directory.listSync()) {
        file.deleteSync();
      }
      await File(path).writeAsBytes(healthy, flush: true);
      expect(await damagePages(12, math.Random(seed)), isTrue);
      await setAside();

      repository = await open();
      // Recording goes on before the finished routes are back.
      final active = await repository.findActiveTrack();
      if (active != null) {
        await storeFixes(
          repository,
          'open',
          phoneFixes('open', 5, seed: 99, first: 800),
        );
      }
      expect(await repository.routesRestored, isTrue);
      expect(repository.routesIncomplete, isFalse);
      final after = <String, String>{
        for (final track in await repository.listTracks())
          ...await valuesBySequence(repository, track.id, readings: false),
      };
      var missing = 0;
      for (final MapEntry(:key, :value) in before.entries) {
        if (after[key] == null) {
          missing += 1;
        } else {
          expect(after[key], value, reason: 'seed $seed, $key');
        }
      }
      lost += missing;
      worst = math.max(worst, missing);
      await repository.close();
      await raw((database) async {
        expect(
          (await database.rawQuery('PRAGMA integrity_check'))
              .single
              .values
              .single,
          'ok',
        );
        expect(await database.rawQuery('PRAGMA foreign_key_check'), isEmpty);
      });
    }
    // ignore: avoid_print
    print('Damaged: ${lost ~/ rounds} of ${before.length} fixes lost on '
        'average, $worst at worst');
    // A page holds up to 9 fixes. On a copy of a phone's database with
    // 16,390 of them, 20 pages cost at most 0.6 %.
    expect(worst, lessThanOrEqualTo(12 * 9));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('damage at the top of a table loses no more than its page', () async {
    var repository = await open();
    await record(repository, 'long', 1500);
    await record(repository, 'open', 300, finish: false, seed: 3);
    Future<Map<String, String>> values({required bool readings}) async =>
        <String, String>{
          for (final track in await repository.listTracks())
            ...await valuesBySequence(repository, track.id, readings: readings),
        };
    final before = await values(readings: true);
    final withoutReadings = await values(readings: false);
    final summary = await repository.routeSummary('long');
    await repository.close();
    await settle();
    final healthy = await File(path).readAsBytes();
    final roots = await raw(
      (database) async => <String, int>{
        for (final row in await database.rawQuery(
          "SELECT name, rootpage FROM sqlite_master WHERE type = 'table'",
        ))
          row['name']! as String: row['rootpage']! as int,
      },
    );
    // The list of tables itself, by a text that is in it once.
    final text = String.fromCharCodes(healthy);
    final list = <int>{
      for (final part in const <String>[
        'CREATE TABLE tracks',
        'CREATE TABLE track_points',
        'CREATE TABLE capture_contexts',
      ])
        text.indexOf(part) ~/ _pageSize + 1,
    }..remove(1);
    expect(list, isNotEmpty);

    for (final (name, page) in <(String, int)>[
      for (final page in list) ('list of tables', page),
      for (final name in const <String>[
        'tracks',
        'track_segments',
        'track_points',
        'trips',
        'trip_legs',
        'tracking_configuration_epochs',
        'capture_contexts',
        'track_summaries',
      ])
        (name, roots[name]!),
    ]) {
      for (final file in directory.listSync()) {
        file.deleteSync();
      }
      await File(path).writeAsBytes(healthy, flush: true);
      expect(await damagePages(1, math.Random(1), page: page), isTrue);
      await setAside();
      repository = await open();
      final active = await repository.findActiveTrack();
      if (name != 'tracks') expect(active?.id, 'open', reason: name);
      expect(await repository.routesRestored, isTrue, reason: name);
      // Without the list of tables only the readings are lost, and without
      // the row of its settings a fix no longer names them.
      final hasReadings = name != 'list of tables';
      final expected = hasReadings ? before : withoutReadings;
      final after = await values(readings: hasReadings);
      expect(after.keys, unorderedEquals(expected.keys), reason: name);
      if (name != 'tracking_configuration_epochs') {
        final changed = <String>[
          for (final MapEntry(:key, :value) in expected.entries)
            if (after[key] != value) key,
        ];
        expect(changed, isEmpty, reason: name);
      }
      final track = (await repository.getTrack('long'))!;
      expect(track.status, TrackStatus.completed, reason: name);
      expect(track.userId, 'user-1');
      expect(track.acceptedPointCount, 1286, reason: name);
      expect(track.totalDistanceMeters, greaterThan(5000), reason: name);
      if (name != 'track_summaries') {
        expect(
          (await repository.routeSummary('long'))!.stopCount,
          summary!.stopCount,
        );
      }
      final segment = (await repository.loadTrackBundle('long')).segments;
      expect(segment.single.segment.distanceMeters,
          closeTo(track.totalDistanceMeters, 1));
      await repository.close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a restore the phone cuts off goes on at the next opening', () async {
    var repository = await open();
    await record(repository, 'long', 1800);
    await record(repository, 'open', 200, finish: false, seed: 3);
    await repository.close();
    await settle();
    expect(await damagePages(6, math.Random(5)), isTrue);
    await setAside();
    final damaged = await File('$path.damaged').readAsBytes();

    // What one undisturbed restore gives.
    repository = await open();
    await repository.routesRestored;
    final expected = <String, String>{
      ...await valuesBySequence(repository, 'long'),
      ...await valuesBySequence(repository, 'open'),
    };
    await repository.close();
    expect(expected.length, greaterThan(1900));

    for (final suffix in const <String>['', '-wal', '-shm']) {
      final file = File('$path$suffix');
      if (file.existsSync()) file.deleteSync();
    }
    final moments = <String>[];
    var copying = true;
    final log = StatementLog(onStatement: () {
      if (!copying) return;
      final at = '${directory.path}/moment-${moments.length}.sqlite';
      for (final suffix in const <String>['', '-wal']) {
        final file = File('$path$suffix');
        if (file.existsSync()) file.copySync('$at$suffix');
      }
      moments.add(at);
    });
    repository = await open(factory: log.factory());
    await repository.routesRestored;
    copying = false;
    await repository.close();
    expect(moments.length, greaterThan(60));

    // The damaged file is still there each time.
    final step = moments.length ~/ 30;
    for (var index = 0; index < moments.length; index += step) {
      final at = moments[index];
      await File('$at.damaged').writeAsBytes(damaged);
      final reopened = await open(at: at);
      expect(await reopened.routesRestored, isTrue);
      expect(
        <String, String>{
          ...await valuesBySequence(reopened, 'long'),
          ...await valuesBySequence(reopened, 'open'),
        },
        expected,
        reason: 'cut off after statement $index',
      );
      await reopened.close();
      File('$at.damaged').deleteSync();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('nothing deleted since comes back, and a copy is read once', () async {
    var repository = await open();
    await record(repository, 'kept', 2500);
    await record(repository, 'deleted', 300, seed: 2);
    await record(repository, 'open', 300, finish: false, seed: 3);
    await repository.close();
    await settle();
    await setAside();

    repository = await open();
    // Before its points were read, and after.
    await repository.deleteTrack('deleted');
    expect(await repository.routesRestored, isTrue);
    expect(
      (await repository.listTracks()).map((track) => track.id).toSet(),
      <String>{'kept', 'open'},
    );
    await repository.completeTrack('open', reason: 'done');
    await repository.deleteTrack('open');
    await repository.close();

    repository = await open();
    await repository.routesRestored;
    expect((await repository.listTracks()).single.id, 'kept');
    expect(await valuesBySequence(repository, 'kept'), hasLength(2500));
    await repository.close();
    await raw((database) async {
      for (final table in const <String>[
        'track_points',
        'track_point_readings',
        'track_segments',
        'capture_contexts',
      ]) {
        expect(
          await database.query(table, where: "track_id <> 'kept'"),
          isEmpty,
          reason: table,
        );
      }
    });
  });

  test('damage during a restore does not cost the routes still waiting',
      () async {
    var repository = await open();
    await record(repository, 'long', 5000);
    await record(repository, 'deleted', 300, seed: 2);
    await record(repository, 'open', 300, finish: false, seed: 3);
    final long = await valuesBySequence(repository, 'long');
    final recording = await valuesBySequence(repository, 'open');
    await repository.close();
    await settle();
    await setAside();

    // The app is killed before the finished routes are back.
    repository = await open();
    await repository.deleteTrack('deleted');
    expect(repository.routesIncomplete, isTrue);
    expect(await repository.lacksFixes('long'), isTrue);
    expect(await repository.lacksFixes('open'), isFalse);
    await repository.completeTrack('open', reason: 'done');
    await record(repository, 'between', 400, seed: 4);
    final between = await valuesBySequence(repository, 'between');
    await repository.close();
    await settle();
    expect(
      (await raw((database) => database.query('database_restore'))).length,
      greaterThan(1),
    );
    await setAside();

    repository = await open();
    await repository.close();
    repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(repository.routesIncomplete, isFalse);
    expect(await repository.lacksFixes('long'), isFalse);
    expect(
      (await repository.listTracks()).map((track) => track.id).toSet(),
      <String>{'long', 'open', 'between'},
    );
    expect(await valuesBySequence(repository, 'long'), long);
    expect(await valuesBySequence(repository, 'open'), recording);
    expect(await valuesBySequence(repository, 'between'), between);
    // Nothing is left to read from the older one.
    expect(File('$path.damaged-older').existsSync(), isFalse);
    expect(File('$path.damaged').existsSync(), isTrue);
    await repository.close();
    await raw((database) async {
      expect(
        (await database.query('database_restore')).single['copied_tracks'],
        '[]',
      );
    });
  });

  test('a damaged file that is gone keeps nobody waiting', () async {
    var repository = await open();
    await record(repository, 'long', 3000);
    await repository.close();
    await settle();
    // So that its pages are to be read one by one.
    final top = await raw(
      (database) async => (await database.rawQuery(
        "SELECT rootpage FROM sqlite_master WHERE name = 'track_points'",
      ))
          .single['rootpage']! as int,
    );
    await damagePages(1, math.Random(1), page: top);
    await setAside();
    repository = await open();
    await repository.close();
    expect(
      (await raw((database) => database.query('database_restore'))).length,
      greaterThan(1),
    );
    // Deleted after its 30 days.
    await File('$path.damaged').delete();

    repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(repository.routesIncomplete, isFalse);
    expect(repository.routesWaitForOpening, isFalse);
    await repository.close();
  });

  test('a damaged index does not hide fixes', () async {
    var repository = await open();
    await record(repository, 'done', 1500);
    await record(repository, 'open', 1500, finish: false, seed: 3);
    final before = <String, String>{
      for (final id in const <String>['done', 'open'])
        ...await valuesBySequence(repository, id, readings: false),
    };
    await repository.close();
    await settle();
    final healthy = await File(path).readAsBytes();
    // The upper pages of an index begin with a 2, the others with a 10, like
    // those of the readings.
    List<int> pagesOf(int type) => <int>[
          for (var page = 1; page < healthy.length ~/ _pageSize; page += 1)
            if (healthy[page * _pageSize] == type) page + 1,
        ];
    final leaves = pagesOf(10);
    expect(leaves.length, greaterThan(40));
    final pages = <int>[
      ...pagesOf(2),
      for (var index = 0; index < leaves.length; index += leaves.length ~/ 8)
        leaves[index],
    ];
    for (var index = 0; index < pages.length; index += 1) {
      for (final file in directory.listSync()) {
        file.deleteSync();
      }
      await File(path).writeAsBytes(healthy, flush: true);
      await damagePages(1, math.Random(index), page: pages[index]);
      await setAside();
      repository = await open();
      expect((await repository.findActiveTrack())?.id, 'open');
      expect(await repository.routesRestored, isTrue);
      final after = <String, String>{
        for (final id in const <String>['done', 'open'])
          ...await valuesBySequence(repository, id, readings: false),
      };
      expect(after.keys, unorderedEquals(before.keys),
          reason: 'page ${pages[index]}');
      expect(after, before, reason: 'page ${pages[index]}');
      await repository.close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('erasing waits for a damaged file that could not be read yet', () async {
    const anna = TrackingOwner(userId: 'anna', organizationId: 'org-1');
    var repository = await open();
    await record(repository, 'annas', 300, userId: anna.userId);
    await record(repository, 'bens', 300, seed: 2);
    final bens = await valuesBySequence(repository, 'bens');
    await repository.close();
    await settle();
    await setAside();
    final damaged = File('$path.damaged');

    // Nobody knows yet whose routes are in it.
    Process.runSync('chmod', <String>['000', damaged.path]);
    repository = await open();
    expect(await repository.listTracks(), isEmpty);
    await repository.eraseOwner(anna);
    expect(await repository.removeTraces(), isFalse);
    expect(damaged.existsSync(), isTrue);
    await record(repository, 'annas-new', 20, seed: 3, userId: anna.userId);
    await repository.close();

    Process.runSync('chmod', <String>['600', damaged.path]);
    repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(
      (await repository.listTracks()).map((track) => track.id).toSet(),
      <String>{'annas-new', 'bens'},
    );
    expect(await valuesBySequence(repository, 'bens'), bens);
    expect(await repository.removeTraces(), isTrue);
    expect(damaged.existsSync(), isFalse);
    await repository.close();
    await raw((database) async {
      expect(await database.query('erased_owners'), isEmpty);
      for (final table in const <String>['trips', 'track_segments']) {
        final column = table == 'trips' ? 'id' : 'track_id';
        expect(
          (await database.query(table)).map((row) => row[column]),
          isNot(contains('annas')),
        );
      }
    });

    // Erased once is not erased for good.
    repository = await open();
    expect(await repository.getTrack('annas-new'), isNotNull);
    await repository.close();
  });

  test('routes recorded in between keep their own values', () async {
    var repository = await open();
    await record(repository, 'before', 400);
    final before = await valuesBySequence(repository, 'before');
    await repository.close();
    await settle();
    await File(path).copy('$path.kept');
    await File(path).delete();

    // The damaged file could not be read at first: a day went by.
    repository = await open();
    await record(repository, 'since', 400, seed: 2);
    final since = await valuesBySequence(repository, 'since');
    await repository.close();
    await File('$path.kept').rename('$path.damaged');

    repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(await valuesBySequence(repository, 'before'), before);
    expect(await valuesBySequence(repository, 'since'), since);
    await repository.close();
  });

  test('a file SQLite cannot read at all leaves an empty database', () async {
    await File('$path.damaged').writeAsBytes(<int>[
      for (var byte = 0; byte < 3 * _pageSize; byte += 1) byte * 7 % 256,
    ]);
    final repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(await repository.listTracks(), isEmpty);
    await record(repository, 'new', 20);
    expect(await valuesBySequence(repository, 'new'), hasLength(20));
    await repository.close();
  });

  test('the routes of 1.0.0 are read from a damaged file too', () async {
    final released = gzip.decode(
      File('test/fixtures/databases/v1_0_0_schema14.sqlite.gz')
          .readAsBytesSync(),
    );
    // As the upgrade gives them.
    await File(path).writeAsBytes(released);
    var repository = await open();
    await packAll(repository);
    final expected = <String, String>{
      for (final track in await repository.listTracks())
        ...await valuesBySequence(repository, track.id),
    };
    await repository.close();
    expect(expected, isNotEmpty);
    for (final suffix in const <String>['', '-wal', '-shm']) {
      final file = File('$path$suffix');
      if (file.existsSync()) file.deleteSync();
    }

    await File('$path.damaged').writeAsBytes(released);
    repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(
      <String, String>{
        for (final track in await repository.listTracks())
          ...await valuesBySequence(repository, track.id),
      },
      expected,
    );
    await repository.close();
  });

  test('damage in 1.0.0 costs no more than its page', () async {
    final released = gzip.decode(
      File('test/fixtures/databases/v1_0_0_schema14.sqlite.gz')
          .readAsBytesSync(),
    );
    await File(path).writeAsBytes(released);
    final (roots, routes) = await raw((database) async {
      final roots = <String, int>{
        for (final row in await database.rawQuery(
          "SELECT name, rootpage FROM sqlite_master WHERE type = 'table'",
        ))
          row['name']! as String: row['rootpage']! as int,
      };
      return (roots, (await database.query('tracks')).length);
    });
    for (final table in const <String>[
      'tracking_health_events',
      'track_segments',
      'tracking_operations',
      'upload_outbox',
      'tracks',
      'trips',
      'trip_legs',
      'track_points',
    ]) {
      for (final file in directory.listSync()) {
        file.deleteSync();
      }
      await File(path).writeAsBytes(released, flush: true);
      await damagePages(1, math.Random(1), page: roots[table]!);
      await setAside();
      final repository = await open();
      expect(repository.routesWaitForOpening, isFalse, reason: table);
      expect(await repository.routesRestored, isTrue, reason: table);
      expect(await repository.listTracks(), hasLength(routes), reason: table);
      await repository.close();
    }
  });
}
