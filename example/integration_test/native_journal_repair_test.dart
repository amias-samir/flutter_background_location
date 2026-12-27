import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
// ignore: implementation_imports
import 'package:flutter_background_location_tracker/src/platform/native_tracker_adapter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
// ignore: depend_on_referenced_packages
import 'package:sqflite/sqflite.dart';

/// Damages the Android journal and lets the native code find it. Needs a
/// fresh install and no permission, so use an emulator, never a phone with
/// routes: Flutter removes the app after the test.
/// `flutter test integration_test/native_journal_repair_test.dart -d emulator-5554`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final path =
      '${Directory.systemTemp.parent.path}/no_backup/'
      'flutter_background_location_pending.db';
  const rows = 400;
  const unreadable = 50;

  testWidgets('readable fixes of a damaged journal are kept', (_) async {
    if (File(path).existsSync()) {
      fail(
        'This app already has a journal, which the test would replace. '
        'Uninstall the app first.',
      );
    }
    Directory(File(path).parent.path).createSync(recursive: true);
    final database = await openDatabase(path, version: 1);
    await database.execute('''
      CREATE TABLE pending_locations (
        event_id TEXT PRIMARY KEY NOT NULL,
        track_id TEXT NOT NULL,
        captured_at INTEGER NOT NULL,
        payload TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        journal_sequence INTEGER NOT NULL UNIQUE
      )
    ''');
    final batch = database.batch();
    for (var i = 0; i < rows; i += 1) {
      final at = DateTime.utc(2026, 1, 1, 8).millisecondsSinceEpoch + i * 5000;
      batch.insert('pending_locations', <String, Object?>{
        'event_id': 'event-${i.toString().padLeft(4, '0')}',
        'track_id': 'journal-test',
        'captured_at': at,
        // One fix cannot be read. It must not keep the others back.
        'payload': i == unreadable
            ? '{'
            : jsonEncode(<String, Object?>{
                'eventId': 'event-${i.toString().padLeft(4, '0')}',
                'trackId': 'journal-test',
                'latitude': 27.7 + i * 0.0001,
                'longitude': 85.3,
                'accuracy': 5.0,
                'timestamp': at,
              }),
        'created_at': at,
        'journal_sequence': i + 1,
      });
    }
    await batch.commit(noResult: true);
    await database.close();

    // Ruin the table page with fix 200; an index page has no latitudes.
    const page = 4096;
    final bytes = File(path).readAsBytesSync();
    var ruined = 0;
    for (var start = page; start < bytes.length; start += page) {
      final text = latin1.decode(bytes.sublist(start, start + page));
      if (!text.contains('event-0200') || !text.contains('latitude')) continue;
      bytes.fillRange(start, start + page, 0xA5);
      ruined += 1;
    }
    expect(ruined, 1);
    File(path).writeAsBytesSync(bytes, flush: true);

    final adapter = NativeTrackerAdapter();
    await adapter.initialize();
    final kept = await adapter.pendingLocations();
    final diagnostic = await adapter.nativeJournalDiagnostic();

    printOnFailure('$diagnostic');
    expect(diagnostic['healthy'], isTrue);
    expect(diagnostic['damagedJournalSetAsideAt'], isNotNull);
    expect(File('$path.damaged').existsSync(), isTrue);
    expect((diagnostic['stats']! as Map)['unreadableRows'], 1);
    // Only the fixes on that page are gone, not the ones behind it.
    expect(kept.length, inInclusiveRange(rows - 30, rows - 2));
    expect(
      kept.map((fix) => fix.eventId),
      containsAll(<String>['event-0049', 'event-0051']),
    );
    expect(kept.first.eventId, 'event-0000');
    expect(kept.last.eventId, 'event-0399');
    // ignore: avoid_print
    print('kept ${kept.length} of $rows fixes');

    // The app opens, and nothing blocks a route.
    final controller = await TrackingClient.open(
      owner: const TrackingOwner(userId: 'journal-test', organizationId: 'x'),
    );
    expect(
      (await (controller as TrackingDiagnosticsController)
              .createSupportReport())
          .health
          .issues
          .map((issue) => issue.code),
      contains('native_journal_repaired'),
    );
    await controller.dispose();

    // Nothing of an erased route stays in the journal, its log or the copy.
    await NativeTrackerAdapter().clearNativeTrackData('journal-test');
    expect(<String>[
      for (final suffix in const <String>['', '-wal', '.damaged'])
        if (File('$path$suffix') case final file
            when file.existsSync() &&
                latin1.decode(file.readAsBytesSync()).contains('event-0'))
          suffix,
    ], isEmpty);
  }, skip: !Platform.isAndroid);
}
