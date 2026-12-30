import 'package:flutter/services.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/export/export_files.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('export_error_test');
  void answer(Object? Function() phone) {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => phone());
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  test("Android's export errors have the package's type", () async {
    answer(
      () => throw PlatformException(
        code: 'export_storage_permission_required',
        message: 'Ask for it first.',
      ),
    );
    await expectLater(
      callExport<String>(channel, 'exportToDownloads', const {}),
      throwsA(
        isA<TrackingExportException>()
            .having(
              (error) => error.code,
              'code',
              'export_storage_permission_required',
            )
            .having((error) => error.message, 'message', 'Ask for it first.'),
      ),
    );

    answer(() => '/storage/route.gpx');
    expect(
      await callExport<String>(channel, 'exportToDownloads', const {}),
      '/storage/route.gpx',
    );
  });

  test('a file that Android could not delete does not count as deleted',
      () async {
    final asked = <Object?>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var stillThere = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      asked.add(<Object?>[call.method, call.arguments]);
      return !stillThere;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    Future<void> delete() => deleteDownloadExport(
          channel,
          directoryName: 'routes',
          fileName: 'walk (1).gpx',
        );

    // One from before the app was installed anew is no longer the app's.
    await expectLater(
      delete(),
      throwsA(
        isA<TrackingExportException>()
            .having((error) => error.code, 'code', 'delete_export_failed')
            .having(
              (error) => error.recoveryAction,
              'recovery',
              TrackingRecoveryActions.retry,
            ),
      ),
    );
    stillThere = false;
    await delete();
    expect(asked, hasLength(2));
    expect(asked.first, <Object?>[
      'deleteDownloadExport',
      <String, Object?>{'directoryName': 'routes', 'fileName': 'walk (1).gpx'},
    ]);
  });

  test('a missing permission is caught like every other error', () {
    const state = TrackingPermissionState(
      location: LocationPermissionLevel.whileInUse,
      locationServiceEnabled: true,
      preciseLocation: true,
      notificationGranted: true,
      activityRecognitionGranted: true,
    );
    const Object thrown = TrackingPermissionException(state);
    expect(
      thrown,
      isA<TrackingException>()
          .having((error) => error.code, 'code', 'not_ready')
          .having(
            (error) => error.recoveryAction,
            'recovery',
            TrackingRecoveryActions.refresh,
          ),
    );
    expect('$thrown', 'Always/background location permission is required.');
  });
}
