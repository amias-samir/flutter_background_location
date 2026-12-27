import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

final class _MemoryWriter implements ExportFileWriter {
  @override
  Future<void> delete(String path) async {}

  @override
  Future<String> write({
    required String fileName,
    required String contents,
    String? mimeType,
  }) async =>
      '/exports/$fileName';
}

/// Every folder of the phone is [path], whatever system runs the test.
final class _OneFolder extends PathProviderPlatform {
  _OneFolder(this.path);

  final String path;

  @override
  Future<String?> getDownloadsPath() async => path;

  @override
  Future<String?> getTemporaryPath() async => path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

/// Export, abort, delete and erase through the controller a host opens.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RepositoryHarness harness;
  late FakeNativeDevice device;
  late Directory folder;

  setUp(() async {
    harness = RepositoryHarness();
    await harness.initialize();
    device = FakeNativeDevice();
    folder = await Directory.systemTemp.createTemp('fbl_opened_services');
    final phoneFolders = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _OneFolder(folder.path);
    addTearDown(() => PathProviderPlatform.instance = phoneFolders);
  });

  tearDown(() async {
    await harness.repository.close();
    await folder.delete(recursive: true);
  });

  Future<TrackingTripController> open([LeasedFakeTracker? tracker]) =>
      TrackingClient.openWithTrips(
        owner: _owner,
        trackerAdapter: tracker ?? LeasedFakeTracker(device),
        repository: harness.repository,
        exportFileWriter: _MemoryWriter(),
        clock: () => harness.now,
      );

  Future<String> startDay(TrackingTripController controller) async =>
      (await controller.startTrip(
        const TripStartRequest(routeId: 'route'),
      ))
          .trip
          .id;

  test('the session is current when a command returns', () async {
    final controller = await open();
    TrackingLifecycleActions actions() =>
        controller.currentSession.allowedActions;
    final tripId = await startDay(controller);
    expect(actions().canPause, isTrue);
    await controller.pauseCurrentTrack();
    expect(actions().canResume, isTrue);
    await controller.resumeCurrentTrack();
    expect(actions().canPause, isTrue);
    await controller.endCurrentDay();
    expect(actions().canStartNew, isTrue);
    await controller.continueTrip(tripId);
    expect(actions().canPause, isTrue);
    await controller.completeCurrentTrack();
    expect(actions().canStartNew, isTrue);
    await controller.dispose();
  });

  test('abort stops the phone and leaves nothing in the way', () async {
    final controller = await open();
    final tripId = await startDay(controller);
    final changes = <TrackHistoryChangeKind>[];
    controller.trackHistoryEvents.listen((event) => changes.add(event.kind));

    final report = await (controller as TrackingPrivacyController)
        .abortCurrentTrack(const AbortTrackRequest());

    expect(report.status, 'completed');
    expect(device.capturing, isFalse);
    expect(device.hasLease, isFalse);
    expect(controller.currentStatus.lifecycle, TrackerLifecycle.idle);
    await pumpEventQueue();
    expect(changes, contains(TrackHistoryChangeKind.updated));
    expect((await controller.getTrip(tripId))!.status, TripStatus.failed);

    // The next route starts, and the aborted one can be deleted.
    await startDay(controller);
    await controller.completeCurrentTrack();
    await controller.deleteTrip(tripId);
    expect(await controller.getTrip(tripId), isNull);
    await controller.dispose();
  });

  test('aborting the second day keeps the first and the Trip', () async {
    final controller = await open();
    final tripId = await startDay(controller);
    await controller.endCurrentDay();
    harness.now = harness.now.add(const Duration(hours: 12));
    await controller.continueTrip(tripId);
    await (controller as TrackingPrivacyController)
        .abortCurrentTrack(const AbortTrackRequest());

    expect((await controller.getTrip(tripId))!.status, TripStatus.suspended);
    final third = await controller.continueTrip(tripId);
    expect(third.leg.legNumber, 3);
    await (controller as TrackingPrivacyController)
        .abortCurrentTrack(const AbortTrackRequest());

    // The aborted day does not stop the user from finishing the Trip.
    final completed = await controller.completeTrip(tripId);
    expect(completed.trip.status, TripStatus.completed);
    final bundle = await controller.loadTripBundle(tripId);
    expect(
      <TrackStatus>[
        for (final leg in bundle.legs)
          (await controller.getTrack(leg.trackId))!.status,
      ],
      <TrackStatus>[
        TrackStatus.completed,
        TrackStatus.failed,
        TrackStatus.failed,
      ],
    );
    await controller.dispose();
  });

  test('an aborted route with an unfinished pause never blocks open', () async {
    final tracker = LeasedFakeTracker(device);
    final controller = await open(tracker);
    final tripId = await startDay(controller);
    tracker.failures['pause'] = StateError('the phone is busy');
    await expectLater(controller.pauseCurrentTrack(), throwsStateError);
    await (controller as TrackingPrivacyController)
        .abortCurrentTrack(const AbortTrackRequest());
    device.killProcess();

    final reopened = await open();
    expect(reopened.currentSession.allowedActions.canStartNew, isTrue);
    expect((await reopened.getTrip(tripId))!.status, TripStatus.failed);
    await reopened.dispose();
  });

  test('erase removes a route that is being recorded', () async {
    final controller = await open();
    final tripId = await startDay(controller);
    await expectLater(
      (controller as TrackingPrivacyController).eraseTrackEverywhere(
        EraseTrackRequest(trackId: tripId, confirmed: false),
      ),
      throwsA(isA<TrackingConflictException>()),
    );
    expect(device.capturing, isTrue);

    final report =
        await (controller as TrackingPrivacyController).eraseTrackEverywhere(
      EraseTrackRequest(trackId: tripId, confirmed: true),
    );
    expect(report.status, 'completed');
    expect(device.capturing, isFalse);
    expect(await controller.getTrack(tripId), isNull);
    expect(await controller.getTrip(tripId), isNull);
    expect(controller.currentStatus.lifecycle, TrackerLifecycle.idle);

    await startDay(controller);
    expect(device.capturing, isTrue);
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('one day of a longer Trip is refused before anything stops', () async {
    final controller = await open();
    final tripId = await startDay(controller);
    await controller.endCurrentDay();
    final second = await controller.continueTrip(tripId);

    await expectLater(
      (controller as TrackingPrivacyController).eraseTrackEverywhere(
        EraseTrackRequest(trackId: second.leg.trackId, confirmed: true),
      ),
      throwsA(
        isA<TrackingException>()
            .having((error) => error.code, 'code', 'track_is_trip_leg'),
      ),
    );
    expect(device.capturing, isTrue);
    expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);
    expect(
      (await controller.getTrack(second.leg.trackId))!.status,
      TrackStatus.active,
    );
    await controller.completeTrip(tripId);
    await controller.dispose();
  });

  test('a failed erase says the route no longer records', () async {
    final tracker = LeasedFakeTracker(device);
    final controller = await open(tracker);
    final tripId = await startDay(controller);
    tracker.failures['clear'] = StateError('the journal is busy');
    await expectLater(
      (controller as TrackingPrivacyController).eraseTrackEverywhere(
        EraseTrackRequest(trackId: tripId, confirmed: true),
      ),
      throwsA(isA<TrackingNativeException>()),
    );
    expect(
        (await controller.getTrack(tripId))!.status, TrackStatus.interrupted);
    expect(controller.currentStatus.lifecycle, TrackerLifecycle.interrupted);

    await (controller as TrackingPrivacyController).eraseTrackEverywhere(
      EraseTrackRequest(trackId: tripId, confirmed: true),
    );
    expect(await controller.getTrack(tripId), isNull);
    await controller.dispose();
  });

  test('V2 exports are written, listed, and deleted', () async {
    final controller = await open();
    final tripId = await startDay(controller);
    await controller.completeCurrentTrack();
    final exports = controller as TrackingExportController;
    final managed = controller as TrackingManagedExportController;

    final operation = await exports.exportTrackV2(
      TrackExportRequest(trackId: tripId, format: TrackExportFormat.gpx),
    );
    final result = await operation.result;
    final file = File(result.destination.localFilePath!);
    expect(await file.readAsString(), contains('<gpx'));
    final shared = await exports.prepareExportForSharing(result);
    expect(await File(shared.path).exists(), isTrue);
    await shared.delete();

    final listed = await managed.listManagedExports(tripId);
    expect(listed.single.state, 'committed');
    await managed.deleteManagedExport(listed.single.id);
    expect(await file.exists(), isFalse);

    // Deleting the route deletes the copies the package made of it.
    final again = await (await exports.exportTrackV2(
      TrackExportRequest(trackId: tripId, format: TrackExportFormat.kml),
    ))
        .result;
    await (controller as TrackingPrivacyController).deleteRecordedTrack(
      DeleteTrackRequest(
        trackId: tripId,
        confirmed: true,
        deleteManagedExports: true,
      ),
    );
    expect(await File(again.destination.localFilePath!).exists(), isFalse);
    expect(await controller.getTrack(tripId), isNull);
    await controller.dispose();
  });
}
