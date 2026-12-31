import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_advanced.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_background_location_tracker/src/platform/native_tracker_adapter.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'native_session_fake.dart';

const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

/// Where the route database is opened, and what the phone is told about it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory folder;
  late String usual;

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    folder = await Directory.systemTemp.createTemp('fbl_route_backup');
    await databaseFactory.setDatabasesPath(folder.path);
    usual = '${folder.path}/flutter_background_location.sqlite';
  });

  tearDown(() => folder.delete(recursive: true));

  Future<TrackingController> open(
    LeasedFakeTracker tracker, {
    TrackingConfiguration configuration = const TrackingConfiguration(),
  }) =>
      TrackingClient.open(
        owner: _owner,
        configuration: configuration,
        trackerAdapter: tracker,
        exportFileWriter: FakeExportFileWriter(),
      );

  test('routes stay out of the backup unless the host asks', () async {
    final tracker = LeasedFakeTracker(FakeNativeDevice());
    await (await open(tracker)).dispose();
    expect(
        tracker.backupCalls, <String>['prepare false', 'apply false $usual']);

    final included = LeasedFakeTracker(FakeNativeDevice());
    await (await open(
      included,
      configuration: const TrackingConfiguration(includeRoutesInBackup: true),
    ))
        .dispose();
    expect(included.backupCalls, <String>['prepare true', 'apply true $usual']);
  });

  test('the database opens where the phone put it', () async {
    final moved = '${folder.path}/no_backup.sqlite';
    final tracker = LeasedFakeTracker(FakeNativeDevice())
      ..routeDatabase = moved;
    await (await open(tracker)).dispose();
    expect(File(moved).existsSync(), isTrue);
    expect(File(usual).existsSync(), isFalse);
    expect(tracker.backupCalls.last, 'apply false $moved');
  });

  test('a replaced database is reported and blocks nothing', () async {
    final controller = await open(LeasedFakeTracker(FakeNativeDevice()));
    Future<List<String>> issues() async => <String>[
          for (final issue
              in (await (controller as TrackingDiagnosticsController)
                      .createSupportReport())
                  .health
                  .issues)
            issue.code,
        ];
    expect(await issues(), isNot(contains('route_database_replaced')));
    // What the phone leaves beside the new database.
    await File('$usual.damaged').writeAsBytes(<int>[7, 7, 7]);
    expect(await issues(), contains('route_database_replaced'));
    final started =
        await controller.startNewTrack(const TrackStartRequest(owner: _owner));
    expect(started.track.status, TrackStatus.active);
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('a phone that cannot do it still records', () async {
    final tracker = LeasedFakeTracker(FakeNativeDevice());
    tracker.failures
      ..['prepareRouteDatabase'] = PlatformException(code: 'busy')
      ..['applyRouteDatabaseBackup'] = PlatformException(code: 'busy');
    final controller = await open(tracker);
    final started =
        await controller.startNewTrack(const TrackStartRequest(owner: _owner));
    expect(started.track.status, TrackStatus.active);
    await controller.completeCurrentTrack();
    await controller.dispose();
    expect(File(usual).existsSync(), isTrue);
  });

  test('native code without the capability is not asked', () async {
    const channel = MethodChannel('flutter_background_location/methods');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final methods = <String>[];
    var capabilities = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      methods.add(call.method);
      return switch (call.method) {
        'getProtocolInfo' => <String, Object?>{
            'version': 2,
            'capabilityCodes': capabilities,
          },
        'prepareRouteDatabase' => '/no_backup/routes.sqlite',
        _ => true,
      };
    });

    final old = NativeTrackerAdapter();
    expect(
      await old.prepareRouteDatabase(
        path: '/databases/routes.sqlite',
        includeInBackup: false,
      ),
      '/databases/routes.sqlite',
    );
    expect(methods, isNot(contains('prepareRouteDatabase')));

    capabilities = <String>[NativeTrackingCapabilities.routeBackupControl];
    expect(
      await NativeTrackerAdapter().prepareRouteDatabase(
        path: '/databases/routes.sqlite',
        includeInBackup: false,
      ),
      '/no_backup/routes.sqlite',
    );
  });
}
