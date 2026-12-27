import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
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

  testWidgets('one damaged page costs the fixes on it, not the routes', (
    _,
  ) async {
    final name = 'damaged_${DateTime.now().microsecondsSinceEpoch}.sqlite';
    final source = SqliteTrackRepository(path: '$databases/$name');
    await source.initialize();
    final trackId = await source.createTrack(
      userId: owner.userId,
      organizationId: owner.organizationId,
      config: const TrackingConfig(),
    );
    await source.markTrackActive(trackId);
    const count = 2000;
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

    // The middle one of the pages that hold the fixes.
    final file = File('$databases/$name');
    final bytes = file.readAsBytesSync();
    final pageSize = bytes[16] * 256 + bytes[17];
    final mark = ascii.encode('fix-');
    final pages = <int>[
      for (var page = 1; page < bytes.length ~/ pageSize; page += 1)
        if (bytes[page * pageSize] == 0x0d &&
            latin1
                    .decode(
                      bytes.sublist(page * pageSize, (page + 1) * pageSize),
                    )
                    .split(ascii.decode(mark))
                    .length >
                3)
          page,
    ];
    final damaged = pages[pages.length ~/ 2] * pageSize;
    bytes.fillRange(damaged, damaged + pageSize, 7);
    file.writeAsBytesSync(bytes, flush: true);

    final controller = await open(name);
    expect(filesOf(name), contains('no_backup/$name.damaged'));
    final restored = (await controller.getTrack(trackId))!;
    expect(restored.status, TrackStatus.completed);
    var fixes = 0;
    final giveUp = DateTime.now().add(const Duration(seconds: 30));
    while (DateTime.now().isBefore(giveUp)) {
      final bundle = await controller.loadTrackBundle(trackId);
      fixes = bundle.segments.fold(0, (sum, part) => sum + part.points.length);
      if (fixes >= count * 0.98) break;
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    expect(fixes, inInclusiveRange(count * 0.98, count - 1));
    debugPrint('Restored on Android: $fixes of $count fixes');
    await controller.dispose();
  }, skip: !Platform.isAndroid);
}
