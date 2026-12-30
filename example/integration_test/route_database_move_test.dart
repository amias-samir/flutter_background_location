import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
// ignore: implementation_imports
import 'package:flutter_background_location_tracker/src/platform/native_tracker_adapter.dart';
// ignore: implementation_imports
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Moves real route databases with the phone's own SQLite. Needs no
/// permission, so use an emulator, never a phone with routes: Flutter removes
/// the app after the test.
/// `flutter test integration_test/route_database_move_test.dart -d emulator-5554`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const owner = TrackingOwner(userId: 'move-test', organizationId: 'test');
  final app = Directory.systemTemp.parent.path;
  final databases = '$app/databases';
  final noBackup = '$app/no_backup';

  List<String> filesOf(String name) => <String>[
    for (final folder in <String>[databases, noBackup])
      if (Directory(folder).existsSync())
        for (final file in Directory(folder).listSync())
          if (file.uri.pathSegments.last.startsWith(name))
            file.path.substring(app.length + 1),
  ]..sort();

  tearDown(() {
    for (final folder in <String>[databases, noBackup]) {
      if (!Directory(folder).existsSync()) continue;
      for (final file in Directory(folder).listSync().whereType<File>()) {
        final name = file.uri.pathSegments.last;
        if (RegExp(
          r'^(source_)?(move|busy|damaged)_\d+\.sqlite',
        ).hasMatch(name)) {
          file.deleteSync();
        }
      }
    }
  });

  /// Records a route and leaves the database as a killed app would: the
  /// newest changes only in the write-ahead log.
  Future<String> leaveKilledDatabase(String name) async {
    final source = SqliteTrackRepository(path: '$databases/source_$name');
    await source.initialize();
    final trackId = await source.createTrack(
      userId: owner.userId,
      organizationId: owner.organizationId,
      config: const TrackingConfig(),
    );
    await source.markTrackActive(trackId);
    await source.completeTrack(trackId, reason: 'test');
    for (final suffix in <String>['', '-wal']) {
      File(
        '$databases/source_$name$suffix',
      ).copySync('$databases/$name$suffix');
    }
    expect(File('$databases/$name-wal').lengthSync(), greaterThan(0));
    await source.close();
    return trackId;
  }

  Future<TrackingController> open(String name, {bool include = false}) =>
      TrackingClient.open(
        owner: owner,
        configuration: TrackingConfiguration(
          databaseName: name,
          includeRoutesInBackup: include,
        ),
      );

  testWidgets('an existing database moves once, with its log', (_) async {
    final name = 'move_${DateTime.now().microsecondsSinceEpoch}.sqlite';
    final trackId = await leaveKilledDatabase(name);

    final first = await open(name);
    expect(
      filesOf(name).where((path) => path.startsWith('databases')),
      isEmpty,
    );
    expect(filesOf(name), contains('no_backup/$name'));
    expect((await first.getTrack(trackId))?.status, TrackStatus.completed);
    await first.dispose();

    final second = await open(name);
    expect((await second.getTrack(trackId))?.status, TrackStatus.completed);
    await second.dispose();

    final included = await open(name, include: true);
    expect(filesOf(name), contains('databases/$name'));
    expect(
      filesOf(name).where((path) => path.startsWith('no_backup')),
      isEmpty,
    );
    expect((await included.getTrack(trackId))?.status, TrackStatus.completed);
    await included.dispose();
  }, skip: !Platform.isAndroid);

  testWidgets('a database somebody else has open stays', (_) async {
    final name = 'busy_${DateTime.now().microsecondsSinceEpoch}.sqlite';
    final trackId = await leaveKilledDatabase(name);
    final other = SqliteTrackRepository(path: '$databases/$name');
    await other.initialize();

    final controller = await open(name);
    expect(filesOf(name), contains('databases/$name'));
    expect(
      filesOf(name).where((path) => path.startsWith('no_backup')),
      isEmpty,
    );
    expect((await controller.getTrack(trackId))?.status, TrackStatus.completed);
    await controller.dispose();
    await other.close();

    // The next open, with nobody else in it, moves it.
    final later = await open(name);
    expect(filesOf(name), contains('no_backup/$name'));
    expect((await later.getTrack(trackId))?.status, TrackStatus.completed);
    await later.dispose();
  }, skip: !Platform.isAndroid);

  testWidgets('a damaged database is kept and a new one starts', (_) async {
    final name = 'damaged_${DateTime.now().microsecondsSinceEpoch}.sqlite';
    Directory(databases).createSync(recursive: true);
    // Neither the package nor Android's own handler may delete the routes.
    File('$databases/$name').writeAsBytesSync(List<int>.filled(8192, 7));
    final controller = await open(name);
    expect(await controller.getTrack('any'), isNull);
    expect(
      filesOf(name),
      containsAll(<String>['no_backup/$name', 'no_backup/$name.damaged']),
    );
    expect(
      File('$noBackup/$name.damaged').readAsBytesSync(),
      List<int>.filled(8192, 7),
    );
    await controller.dispose();

    // The same for a database that was moved before.
    File('$noBackup/$name').writeAsBytesSync(List<int>.filled(4096, 9));
    await (await open(name)).dispose();
    expect(
      File('$noBackup/$name.damaged').readAsBytesSync(),
      List<int>.filled(4096, 9),
    );
  }, skip: !Platform.isAndroid);

  /// A finished route with [count] fixes in a new, closed database at [path].
  Future<String> routeWithFixes(String path, int count) async {
    final source = SqliteTrackRepository(path: path);
    await source.initialize();
    final trackId = await source.createTrack(
      userId: owner.userId,
      organizationId: owner.organizationId,
      config: const TrackingConfig(),
    );
    await source.markTrackActive(trackId);
    final random = math.Random(1);
    final start = DateTime.now().toUtc().subtract(const Duration(hours: 5));
    await source.ingestBatch((session) async {
      for (var index = 0; index < count; index += 1) {
        await session.append(
          PointWriteRequest(
            trackId: trackId,
            sample: LocationSample(
              latitude: 0.5 + index * 4e-5,
              longitude: 0.5 + random.nextDouble() * 1e-5,
              capturedAt: start.add(Duration(seconds: 5 * index)),
              horizontalAccuracy: 5,
              speed: 1.3,
              eventId: 'fix-$index',
              trackId: trackId,
            ),
            activity: ActivitySnapshot.unknown(),
            motionState: MotionState.moving,
            accepted: true,
            qualityFlags: 0,
          ),
          null,
          null,
        );
      }
    });
    await source.completeTrack(trackId, reason: 'test');
    await source.close();
    return trackId;
  }

  /// Overwrites the middle one of the pages that hold the fixes in the
  /// database [file], which may be open.
  void damageFixes(File file) {
    final bytes = file.readAsBytesSync();
    final pageSize = bytes[16] * 256 + bytes[17];
    const mark = 'fix-';
    final pages = <int>[
      for (var page = 1; page < bytes.length ~/ pageSize; page += 1)
        if (bytes[page * pageSize] == 0x0d &&
            latin1
                    .decode(
                      bytes.sublist(page * pageSize, (page + 1) * pageSize),
                    )
                    .split(mark)
                    .length >
                3)
          page,
    ];
    final damaged = pages[pages.length ~/ 2] * pageSize;
    final access = file.openSync(mode: FileMode.append);
    try {
      access.setPositionSync(damaged);
      access.writeFromSync(List<int>.filled(pageSize, 7));
      access.flushSync();
    } finally {
      access.closeSync();
    }
    final written = file.readAsBytesSync();
    expect(written.length, bytes.length);
    expect(written.sublist(damaged, damaged + pageSize), everyElement(7));
  }

  Future<int> fixesOf(TrackingController controller, String trackId) async {
    final bundle = await controller.loadTrackBundle(trackId);
    return bundle.segments.fold<int>(
      0,
      (sum, part) => sum + part.points.length,
    );
  }

  testWidgets('one damaged page costs the fixes on it, not the routes', (
    _,
  ) async {
    final name = 'damaged_${DateTime.now().microsecondsSinceEpoch}.sqlite';
    const count = 2000;
    final trackId = await routeWithFixes('$databases/$name', count);
    damageFixes(File('$databases/$name'));

    final controller = await open(name);
    expect(filesOf(name), contains('no_backup/$name.damaged'));
    final restored = (await controller.getTrack(trackId))!;
    expect(restored.status, TrackStatus.completed);
    var fixes = 0;
    final giveUp = DateTime.now().add(const Duration(seconds: 30));
    while (DateTime.now().isBefore(giveUp)) {
      fixes = await fixesOf(controller, trackId);
      if (fixes >= count * 0.98) break;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(fixes, inInclusiveRange(count * 0.98, count - 1));
    debugPrint('Restored on Android: $fixes of $count fixes');
    await controller.dispose();
  }, skip: !Platform.isAndroid);

  // The database is checked once a day. In between, Android's own handler
  // answers the first damaged page a read comes across by deleting the whole
  // file. The package keeps the file and its log open, writes them out and
  // reads the routes back. Only Android itself can show that: its handler,
  // its file system and its SQLite.
  testWidgets('a page damaged after the day\'s check costs its fixes, not the '
      'routes', (_) async {
    final name = 'damaged_${DateTime.now().microsecondsSinceEpoch}.sqlite';
    // `--dart-define=fixes=120000` makes a database of 75 MiB.
    const count = int.fromEnvironment('fixes', defaultValue: 2000);
    // One route can be read whole up to 100,000 fixes.
    final routes = <String>[
      for (var route = 0; route * 50000 < count; route += 1)
        await routeWithFixes(
          '$databases/$name',
          math.min(50000, count - route * 50000),
        ),
    ];
    Future<int> fixesOfAll(TrackingController controller) async {
      var fixes = 0;
      for (final route in routes) {
        fixes += await fixesOf(controller, route);
      }
      return fixes;
    }

    // Opened whole: the day's check has seen it.
    final whole = await open(name);
    expect(await fixesOfAll(whole), count);
    await whole.dispose();
    final file = File('$noBackup/$name');
    final bytes = file.lengthSync();
    damageFixes(file);
    // Nothing looks again today, so only a read can find the page.
    expect(
      await NativeTrackerAdapter().isRouteDatabaseDamaged(file.path),
      isFalse,
    );

    final opened = Stopwatch()..start();
    final controller = await open(name);
    var fixes = 0;
    var refused = 0;
    final giveUp = DateTime.now().add(const Duration(minutes: 3));
    while (DateTime.now().isBefore(giveUp)) {
      try {
        fixes = await fixesOfAll(controller);
        if (fixes >= count * 0.98 &&
            File('${file.path}.damaged').existsSync()) {
          break;
        }
      } on Object {
        // Android closed the database and deleted it.
        refused += 1;
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    debugPrint(
      'Deleted by Android and read back: $fixes of $count fixes, '
      '${bytes ~/ 1024} KiB, ${opened.elapsed.inSeconds} s, '
      '$refused reads refused',
    );
    expect(filesOf(name), contains('no_backup/$name.damaged'));
    expect(fixes, inInclusiveRange(count * 0.98, count - 1));
    for (final route in routes) {
      expect((await controller.getTrack(route))?.status, TrackStatus.completed);
    }
    final issues = <String>{
      for (final issue
          in (controller as TrackingDiagnosticsController).currentHealth.issues)
        issue.code,
    };
    expect(issues, contains('route_database_replaced'));
    expect(issues, isNot(contains('route_database_lost')));
    await controller.dispose();
  }, skip: !Platform.isAndroid);

  // SQLite does not fold its log into a database whose name is gone, and the
  // log holds everything since the last checkpoint. Here that is a route the
  // user deleted a moment before: without the log it would come back.
  testWidgets('what was only in the log when Android deleted the database is '
      'kept too', (_) async {
    final name = 'damaged_${DateTime.now().microsecondsSinceEpoch}.sqlite';
    const count = 2000;
    final trackId = await routeWithFixes('$databases/$name', count);
    final deleted = await routeWithFixes('$databases/$name', 5);

    final controller = await open(name);
    final file = File('$noBackup/$name');
    expect((await controller.getTrack(deleted))?.status, TrackStatus.completed);
    await controller.deleteTrack(deleted);
    expect(await controller.getTrack(deleted), isNull);
    expect(File('${file.path}-wal').lengthSync(), greaterThan(0));

    damageFixes(file);
    // Another connection reads the page from the disk, and Android deletes
    // the database the app has open.
    final reader = SqliteTrackRepository(
      path: file.path,
      singleInstance: false,
    );
    Object? refusal;
    try {
      await reader.initialize();
      await reader.loadTrackBundle(trackId);
    } on Object catch (error) {
      refusal = error;
    }
    expect(refusal, isNotNull, reason: 'The damaged page was not read.');

    var fixes = 0;
    final giveUp = DateTime.now().add(const Duration(minutes: 1));
    while (DateTime.now().isBefore(giveUp)) {
      try {
        fixes = await fixesOf(controller, trackId);
        if (fixes >= count * 0.98 &&
            File('${file.path}.damaged').existsSync()) {
          break;
        }
      } on Object {
        // Android closed the database and deleted it.
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(filesOf(name), contains('no_backup/$name.damaged'));
    expect(fixes, inInclusiveRange(count * 0.98, count - 1));
    expect(await controller.getTrack(deleted), isNull);
    try {
      await reader.close();
    } on Object {
      // Android closed it already.
    }
    await controller.dispose();
  }, skip: !Platform.isAndroid);
}
