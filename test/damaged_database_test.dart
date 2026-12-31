import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'damaged_copies.dart';
import 'point_layout_support.dart';
import 'statement_log.dart';

// A route database with damaged pages: native code sets it aside, and what
// SQLite can still read moves to the new one.

const _pageSize = 4096;

/// Of the pages with fixes, every how manyth is damaged in turn.
const _everyLeaf = int.fromEnvironment('everyLeaf', defaultValue: 12);

/// What a phone's storage leaves of a page.
enum _Damage {
  /// Something else was written there.
  overwritten,

  /// It was never written, or given back.
  zeroed,

  /// Only one half of it was written: the other is from another time.
  firstHalf,
  secondHalf,
}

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

  /// Damages [count] pages, each in the next of [kinds], and returns whether
  /// SQLite's quick check notices. Never the first page unless [page] names
  /// it; [after] bytes at the start of each page are left alone.
  Future<bool> damagePages(
    int count,
    math.Random random, {
    int? page,
    List<_Damage> kinds = const <_Damage>[_Damage.overwritten],
    int after = 0,
  }) async {
    final file = await File(path).open(mode: FileMode.append);
    final pages = await file.length() ~/ _pageSize;
    for (var i = 0; i < count; i += 1) {
      final kind = kinds[i % kinds.length];
      final start = kind == _Damage.secondHalf ? _pageSize ~/ 2 : after;
      final end = kind == _Damage.firstHalf ? _pageSize ~/ 2 : _pageSize;
      await file.setPosition(
        (page == null ? 1 + random.nextInt(pages - 1) : page - 1) * _pageSize +
            start,
      );
      await file.writeFrom(<int>[
        for (var byte = start; byte < end; byte += 1)
          kind == _Damage.zeroed ? 0 : random.nextInt(256),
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

  /// As native code does, which keeps the copy from before, and marks a copy
  /// until its routes are read. [marked] is false for a copy that a version
  /// of the package from before the mark set aside.
  Future<void> setAside({bool marked = true}) async {
    keepOlderDamagedCopies(path);
    if (marked) await File('$path.damaged.unread').create();
    await File(path).rename('$path.damaged');
    for (final suffix in const <String>['-wal', '-shm', '-journal']) {
      final file = File('$path$suffix');
      if (file.existsSync()) file.deleteSync();
    }
  }

  /// What lies beside the database of its damaged copies and their marks.
  List<String> copies() => <String>[
        for (final file in directory.listSync())
          if (file.path.contains('.damaged')) file.path.substring(path.length),
      ]..sort();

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

  test('20 damaged pages cost at most 1 % of 20,000 fixes', () async {
    var repository = await open();
    await record(repository, 'long', 15000);
    await record(repository, 'short', 4000, seed: 2);
    await record(repository, 'open', 1000, finish: false, seed: 3);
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
      expect(
        await damagePages(
          20,
          math.Random(seed),
          kinds: <_Damage>[
            for (var kind = 0; kind < _Damage.values.length; kind += 1)
              _Damage.values[(seed + kind) % _Damage.values.length],
          ],
        ),
        isTrue,
      );
      await setAside();

      repository = await open();
      // Recording goes on before the finished routes are back.
      final active = await repository.findActiveTrack();
      if (active != null) {
        await storeFixes(
          repository,
          'open',
          phoneFixes('open', 5, seed: 99, first: 1100),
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
    expect(worst, lessThanOrEqualTo(before.length ~/ 100));
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('a page written only in part costs no more than its own fixes',
      () async {
    var repository = await open();
    await record(repository, 'long', 2400);
    await record(repository, 'open', 300, finish: false, seed: 3);
    final before = <String, String>{
      for (final trackId in const <String>['long', 'open'])
        ...await valuesBySequence(repository, trackId, readings: false),
    };
    await repository.close();
    await settle();
    final healthy = await File(path).readAsBytes();
    final root = await raw(
      (database) async => (await database.rawQuery(
        "SELECT rootpage FROM sqlite_master WHERE name = 'track_points'",
      ))
          .single['rootpage']! as int,
    );
    // The pages of the fixes: those with rows, and those above them.
    final above = <int>[];
    final leaves = <int>[];
    final rows = <int, int>{};
    void visit(int page) {
      final view = ByteData.sublistView(
        healthy,
        (page - 1) * _pageSize,
        page * _pageSize,
      );
      if (view.getUint8(0) != 5) {
        rows[page] = view.getUint16(3);
        return leaves.add(page);
      }
      above.add(page);
      for (var cell = 0; cell < view.getUint16(3); cell += 1) {
        visit(view.getUint32(view.getUint16(12 + 2 * cell)));
      }
      visit(view.getUint32(8));
    }

    visit(root);
    expect(above, isNotEmpty);
    expect(leaves.length, greaterThan(200));

    var worst = 0;
    var unnoticed = 0;
    final tooMany = <String>[];
    for (final (index, page) in <int>[
      ...above,
      for (var leaf = 0; leaf < leaves.length; leaf += _everyLeaf) leaves[leaf],
    ].indexed) {
      for (final kind in const <_Damage>[
        _Damage.firstHalf,
        _Damage.secondHalf,
      ]) {
        for (final file in directory.listSync()) {
          file.deleteSync();
        }
        await File(path).writeAsBytes(healthy, flush: true);
        // SQLite's check does not see every page of this kind.
        if (!await damagePages(
          1,
          math.Random(index),
          page: page,
          kinds: <_Damage>[kind],
        )) {
          unnoticed += 1;
        }
        await setAside();
        repository = await open();
        expect(await repository.routesRestored, isTrue);
        final after = <String, String>{
          for (final track in await repository.listTracks())
            ...await valuesBySequence(repository, track.id, readings: false),
        };
        var missing = 0;
        for (final MapEntry(:key, :value) in before.entries) {
          if (after[key] == null) {
            missing += 1;
          } else {
            expect(after[key], value, reason: 'page $page, $kind, $key');
          }
        }
        expect(
          after.keys.where((key) => !before.containsKey(key)),
          isEmpty,
          reason: 'page $page, $kind',
        );
        // Nothing but the rows of the page itself; none for a page above.
        if (missing > (rows[page] ?? 0)) {
          tooMany.add('page $page of ${rows[page] ?? 0} rows, ${kind.name}: '
              '$missing');
        }
        worst = math.max(worst, missing);
        await repository.close();
      }
    }
    expect(tooMany, isEmpty);
    // ignore: avoid_print
    print('Half-written pages: $worst fixes lost at worst, '
        '$unnoticed pages SQLite did not notice');
  }, timeout: const Timeout(Duration(minutes: 5)));

  // SQLite trusts the order of a table. A page of the routes that holds the
  // rows of another time can make it pass over routes on healthy pages
  // without a word, so the rows read are counted against those the pages say
  // they hold.
  test('a page of the routes written only in part costs no more than its own',
      () async {
    var repository = await open();
    const routes = 240;
    for (var route = 0; route < routes; route += 1) {
      await record(repository, 'route-$route', 2, seed: route + 1);
    }
    await repository.close();
    await settle();
    final healthy = await File(path).readAsBytes();
    final root = await raw(
      (database) async => (await database.rawQuery(
        "SELECT rootpage FROM sqlite_master WHERE name = 'tracks'",
      ))
          .single['rootpage']! as int,
    );
    final leaves = <int>[];
    final rows = <int, int>{};
    void visit(int page) {
      final view = ByteData.sublistView(
        healthy,
        (page - 1) * _pageSize,
        page * _pageSize,
      );
      if (view.getUint8(0) != 5) {
        rows[page] = view.getUint16(3);
        return leaves.add(page);
      }
      for (var cell = 0; cell < view.getUint16(3); cell += 1) {
        visit(view.getUint32(view.getUint16(12 + 2 * cell)));
      }
      visit(view.getUint32(8));
    }

    visit(root);
    expect(leaves.length, greaterThan(20));

    const half = _pageSize ~/ 2;
    final tooMany = <String>[];
    var unnoticed = 0;
    var cases = 0;
    for (var leaf = 1; leaf < leaves.length; leaf += 3) {
      final page = leaves[leaf];
      // The half that was not written is from another time: here a page of
      // the same table, or whatever lay there before.
      final other = leaves[(leaf + leaves.length ~/ 2) % leaves.length];
      final random = math.Random(leaf);
      for (final (name, start, bytes) in <(String, int, List<int>)>[
        (
          'second half of another page',
          half,
          healthy.sublist((other - 1) * _pageSize + half, other * _pageSize),
        ),
        (
          'first half of another page',
          0,
          healthy.sublist(
              (other - 1) * _pageSize, (other - 1) * _pageSize + half),
        ),
        (
          'second half of something else',
          half,
          <int>[for (var byte = 0; byte < half; byte += 1) random.nextInt(256)],
        ),
      ]) {
        cases += 1;
        for (final file in directory.listSync()) {
          file.deleteSync();
        }
        final damaged = Uint8List.fromList(healthy)
          ..setRange(
            (page - 1) * _pageSize + start,
            (page - 1) * _pageSize + start + half,
            bytes,
          );
        await File(path).writeAsBytes(damaged, flush: true);
        final noticed = await raw((database) async {
          try {
            final answer = await database.rawQuery('PRAGMA quick_check(1)');
            return answer.single.values.single != 'ok';
          } on DatabaseException {
            return true;
          }
        });
        if (!noticed) unnoticed += 1;
        await setAside();
        repository = await open();
        expect(await repository.routesRestored, isTrue);
        final restored = <String>{
          for (final track in await repository.listTracks()) track.id,
        };
        final missing = <String>[
          for (var route = 0; route < routes; route += 1)
            if (!restored.contains('route-$route')) 'route-$route',
        ];
        // Nothing but the routes of the page itself.
        if (missing.length > rows[page]!) {
          tooMany.add('page $page of ${rows[page]} routes, $name: '
              '${missing.length} missing');
        }
        // And every route that is back has its fixes.
        for (final trackId in restored) {
          final track = (await repository.getTrack(trackId))!;
          if (track.acceptedPointCount + track.rejectedPointCount != 2) {
            tooMany.add('page $page, $name: $trackId lacks fixes');
          }
        }
        await repository.close();
      }
    }
    expect(tooMany, isEmpty);
    // ignore: avoid_print
    print('Half-written pages of the routes: $cases cases, '
        '$unnoticed that SQLite did not notice');
  }, timeout: const Timeout(Duration(minutes: 5)));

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
      // The first page, below the 100 bytes that say what the file is.
      ('list of tables', 1),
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
      expect(
        await damagePages(
          1,
          math.Random(1),
          page: page,
          after: page == 1 ? 100 : 0,
        ),
        isTrue,
      );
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

  // Known, and left for after the second field test (round 3, S2): the first
  // 100 bytes say how large a page is and which pages are free. Without them
  // nothing of the file is read, although every other page is fine. Reading
  // on with the page size of the new database would bring back what was
  // deleted before the package overwrote deleted rows, so it needs more than
  // that. Until then this pins what is kept: the app opens and records, and
  // the file stays where it is.
  test('a first page that is gone still costs every route of the file',
      () async {
    var repository = await open();
    await record(repository, 'long', 1500);
    await record(repository, 'open', 300, finish: false, seed: 3);
    await repository.close();
    await settle();
    final healthy = await File(path).readAsBytes();
    for (final kind in const <_Damage>[
      _Damage.overwritten,
      _Damage.zeroed,
      _Damage.firstHalf,
    ]) {
      for (final file in directory.listSync()) {
        file.deleteSync();
      }
      await File(path).writeAsBytes(healthy, flush: true);
      expect(
        await damagePages(1, math.Random(1), page: 1, kinds: <_Damage>[kind]),
        isTrue,
      );
      await setAside();
      repository = await open();
      expect(await repository.routesRestored, isTrue, reason: kind.name);
      expect(await repository.listTracks(), isEmpty, reason: kind.name);
      expect(File('$path.damaged').existsSync(), isTrue, reason: kind.name);
      await record(repository, 'new', 20);
      expect(await valuesBySequence(repository, 'new'), hasLength(20));
      await repository.close();
    }
  });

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

  test('a restore cut off at its very end still measures its parts', () async {
    var repository = await open();
    await record(repository, 'long', 600);
    await record(repository, 'short', 60, seed: 2);
    await repository.close();
    await settle();
    final root = await raw(
      (database) async => (await database.rawQuery(
        "SELECT rootpage FROM sqlite_master WHERE name = 'track_segments'",
      ))
          .single['rootpage']! as int,
    );
    // The parts of the routes are gone, so they are made from the fixes.
    await damagePages(1, math.Random(2), page: root);
    await setAside();
    final damaged = await File('$path.damaged').readAsBytes();

    Future<List<Map<String, Object?>>> parts(String at) async {
      final database = await databaseFactoryFfi.openDatabase(
        at,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      try {
        return await database.rawQuery(
          'SELECT track_id, start_sequence, end_sequence, '
          'accepted_point_count, ROUND(distance_m, 3) AS length, ended_at, '
          'pause_reason FROM track_segments ORDER BY track_id, start_sequence',
        );
      } finally {
        await database.close();
      }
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
    expect(await repository.routesRestored, isTrue);
    copying = false;
    await repository.close();
    final expected = await parts(path);
    expect(
      expected.where((part) => part['pause_reason'] == 'database_damaged'),
      isNotEmpty,
    );
    expect(expected.map((part) => part['ended_at']), isNot(contains(null)));
    expect(expected.map((part) => part['length']), isNot(contains(0)));

    // The last statements of the restore, one by one.
    for (var index = math.max(0, moments.length - 40);
        index < moments.length;
        index += 1) {
      final at = moments[index];
      await File('$at.damaged').writeAsBytes(damaged);
      final reopened = await open(at: at);
      expect(await reopened.routesRestored, isTrue);
      await reopened.close();
      expect(
        await parts(at),
        expected,
        reason: 'cut off after statement $index of ${moments.length}',
      );
      File('$at.damaged').deleteSync();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a row numbered near the largest number ends the reading', () async {
    var repository = await open();
    await record(repository, 'first', 20);
    await record(repository, 'last', 20, seed: 2);
    await repository.close();
    await settle();
    // Such a number comes from a damaged page as a rule. Counting on from
    // it would start over at the first row, for ever.
    await raw(
      (database) => database.rawUpdate(
        "UPDATE tracks SET rowid = 9223372036854775800 WHERE id = 'last'",
      ),
    );
    await setAside();

    repository = await open().timeout(const Duration(seconds: 20));
    expect(await repository.routesRestored, isTrue);
    expect(
      <String>{for (final track in await repository.listTracks()) track.id},
      <String>{'first', 'last'},
    );
    expect(await valuesBySequence(repository, 'last'), hasLength(20));
    await repository.close();
  });

  test('more open routes than a statement can name are all read', () async {
    // Android before 11 binds at most 999 values to a statement. One that
    // fails reads as damage, row by row, before the app has opened. Routes
    // that were interrupted and never finished stay open.
    const open_ = 1001;
    var repository = await open();
    await record(repository, 'finished', 40);
    for (var route = 0; route < open_; route += 1) {
      await record(repository, 'open-$route', 2, finish: false, seed: route);
      await repository.interruptTrack('open-$route', reason: 'reboot');
    }
    await repository.close();
    await settle();
    await setAside();

    final log = StatementLog();
    repository = await open(factory: log.factory());
    expect(await repository.routesRestored, isTrue);
    expect(
      log.statements.map((statement) => statement.$2).reduce(math.max),
      lessThan(999),
    );
    expect(await valuesBySequence(repository, 'finished'), hasLength(40));
    for (final route in const <int>[0, 499, 500, open_ - 1]) {
      expect(
        await valuesBySequence(repository, 'open-$route'),
        hasLength(2),
        reason: 'route $route',
      );
    }
    expect(
      await raw(
        (database) => database.rawQuery(
          'SELECT COUNT(*) AS fixes FROM track_points',
        ),
      ),
      <Map<String, Object?>>[
        <String, Object?>{'fixes': 40 + 2 * open_},
      ],
    );
    await repository.close();
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a copy is marked as unread until every route is back', () async {
    for (final marked in const <bool>[true, false]) {
      for (final file in directory.listSync()) {
        file.deleteSync();
      }
      var repository = await open();
      await record(repository, 'long', 1800);
      await repository.close();
      await settle();
      expect(await damagePages(4, math.Random(5)), isTrue);
      await setAside(marked: marked);

      // The app ends before the routes are back: the phone must keep the
      // copy, however old it gets.
      repository = await open();
      expect(repository.routesIncomplete, isTrue);
      await repository.close();
      expect(copies(), <String>['.damaged', '.damaged.unread'],
          reason: 'marked by the phone: $marked');

      repository = await open();
      expect(await repository.routesRestored, isTrue);
      expect(copies(), <String>['.damaged'], reason: 'its 30 days begin');

      // And again, with the first copy read: only the new one is marked.
      await repository.close();
      await settle();
      expect(await damagePages(4, math.Random(6)), isTrue);
      await setAside();
      expect(
        copies(),
        <String>['.damaged', '.damaged-older', '.damaged.unread'],
      );
      repository = await open();
      expect(await repository.routesRestored, isTrue);
      expect(copies(), <String>['.damaged']);
      await repository.close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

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

  test('a third and a fourth damaged database cost no route still waiting',
      () async {
    const anna = TrackingOwner(userId: 'anna', organizationId: 'org-1');
    for (final erases in const <bool>[false, true]) {
      for (final file in directory.listSync()) {
        file.deleteSync();
      }
      // Four databases, one after the other, and none is read to the end
      // before the next one is damaged.
      final stored = <String, Map<String, String>>{};
      var repository = await open();
      for (var round = 1; round <= 4; round += 1) {
        final id = 'round-$round';
        await record(repository, id, 1500, seed: round);
        stored[id] = await valuesBySequence(repository, id);
        if (round == 1) {
          await record(repository, 'annas', 200, seed: 9, userId: anna.userId);
        }
        await repository.close();
        await settle();
        await setAside();
        repository = await open();
        expect(repository.routesIncomplete, isTrue);
        expect(await repository.lacksFixes('round-1'), isTrue);
      }
      expect(copies(), <String>[
        '.damaged',
        '.damaged-older',
        '.damaged-older-2',
        '.damaged-older-2.unread',
        '.damaged-older-3',
        '.damaged-older-3.unread',
        '.damaged-older.unread',
        '.damaged.unread',
      ]);
      if (erases) await repository.eraseOwner(anna);
      // The app ends once more in the middle of it.
      await repository.close();
      repository = await open();
      expect(await repository.routesRestored, isTrue);
      expect(repository.routesIncomplete, isFalse);
      expect(
        (await repository.listTracks()).map((track) => track.id).toSet(),
        <String>{...stored.keys, if (!erases) 'annas'},
      );
      for (final MapEntry(key: id, value: fixes) in stored.entries) {
        expect(await repository.lacksFixes(id), isFalse, reason: id);
        expect(await valuesBySequence(repository, id), fixes, reason: id);
      }
      // Nothing is left to read from the older ones. An erase takes the
      // newest one as well, at the latest when the app opens again.
      if (erases) expect(await repository.removeTraces(), isTrue);
      expect(copies(), <String>[if (!erases) '.damaged'], reason: '$erases');
      await repository.close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('erasing a person deletes every damaged copy', () async {
    final repository = await open();
    await record(repository, 'kept', 20);
    for (final copy in const <String>[
      '.damaged',
      '.damaged-older',
      '.damaged-older-2',
      '.damaged-older-7',
    ]) {
      await File('$path$copy').writeAsBytes(List<int>.filled(1000, 7));
      await File('$path$copy.unread').create();
    }
    // The app ended while this one moved on: its log went first.
    await File('$path.damaged-older-8-wal').writeAsBytes(<int>[7]);
    expect((await repository.storageBytes()).damagedCopy, 4001);
    expect(await repository.removeTraces(), isTrue);
    expect(copies(), isEmpty);
    expect((await repository.listTracks()).single.id, 'kept');
    await repository.close();
  });

  test('how far a copy was read stays with the copy wherever it lies',
      () async {
    var repository = await open();
    await record(repository, 'first', 1500);
    await record(repository, 'deleted', 200, seed: 2);
    final first = await valuesBySequence(repository, 'first');
    await repository.close();
    await settle();
    await setAside();
    repository = await open();
    await repository.deleteTrack('deleted');
    await record(repository, 'second', 1500, seed: 3);
    await repository.close();

    // The phone ended the app after it had moved the copy, before it moved
    // the database: the database that says how far it was read goes on.
    await File('$path.damaged').rename('$path.damaged-older-2');
    await File('$path.damaged.unread').rename('$path.damaged-older-2.unread');
    repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(
      (await repository.listTracks()).map((track) => track.id).toSet(),
      <String>{'first', 'second'},
    );
    expect(await valuesBySequence(repository, 'first'), first);
    expect(copies(), isEmpty);
    await repository.close();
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

  // A file that is set aside before it is opened never goes through the
  // upgrade, so what the upgrade does to old rows is done while they are
  // read.
  test('rows of 1.0.0 come back as the upgrade leaves them', () async {
    final released = gzip.decode(
      File('test/fixtures/databases/v1_0_0_schema14.sqlite.gz')
          .readAsBytesSync(),
    );
    await File(path).writeAsBytes(released);
    // What 1.0.0 left behind: the text of an error with an upload, with a
    // fix and in the health log, and a Trip whose day was aborted.
    await raw((database) async {
      final trip = (await database.query(
        'trips',
        where: "status = 'active'",
      ))
          .single;
      final aborted = trip['current_leg_track_id']! as String;
      await database.update(
        'tracks',
        <String, Object?>{'status': 'failed'},
        where: 'id = ?',
        whereArgs: <Object?>[aborted],
      );
      final uploaded = (await database.query(
        'tracks',
        where: "status = 'completed'",
        limit: 1,
      ))
          .single['id']! as String;
      await database.insert('upload_outbox', <String, Object?>{
        'id': 'outbox-1',
        'track_id': uploaded,
        'kind': 'points',
        'idempotency_key': 'key-1',
        'attempt_count': 2,
        'last_error': 'PRIVATE server said no',
        'next_attempt_at': '2026-01-01T00:00:00.000Z',
        'created_at': '2026-01-01T00:00:00.000Z',
        'updated_at': '2026-01-01T00:00:00.000Z',
      });
      expect(
        await database.rawUpdate(
          "UPDATE track_points SET last_sync_error = 'PRIVATE fix', "
          "sync_state = 'pending' WHERE track_id = ? AND accepted = 1",
          <Object?>[uploaded],
        ),
        greaterThan(0),
      );
      expect(
        await database.rawUpdate(
          'UPDATE tracking_health_events SET details_json = ?',
          <Object?>['{"error":"PRIVATE health"}'],
        ),
        greaterThan(0),
      );
    });
    await settle();
    final old = await File(path).readAsBytes();

    Future<List<Map<String, Object?>>> trips(SqliteTrackRepository store) =>
        raw(
          (database) => database.rawQuery(
            'SELECT id, status, suspended_at, ended_at FROM trips ORDER BY id',
          ),
        );
    Future<bool> hasOldText() async =>
        latin1.decode(await File(path).readAsBytes()).contains('PRIVATE');

    var repository = await open();
    final upgraded = await trips(repository);
    await repository.close();
    await settle();
    expect(upgraded.map((trip) => trip['status']), isNot(contains('active')));
    expect(await hasOldText(), isFalse);
    for (final file in directory.listSync()) {
      file.deleteSync();
    }

    await File('$path.damaged').writeAsBytes(old);
    await File('$path.damaged.unread').create();
    repository = await open();
    expect(await repository.routesRestored, isTrue);
    expect(await trips(repository), upgraded);
    await repository.close();
    await settle();
    expect(await hasOldText(), isFalse);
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
