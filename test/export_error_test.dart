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
