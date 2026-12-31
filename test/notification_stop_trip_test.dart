import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

const _owner = TrackingOwner(userId: 'user-1', organizationId: 'org-1');

/// Stop in the Android notification ends the day of a Trip and completes a
/// route started on its own.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RepositoryHarness harness;
  late FakeNativeDevice device;

  setUp(() async {
    harness = RepositoryHarness();
    await harness.initialize();
    device = FakeNativeDevice();
  });

  tearDown(() => harness.repository.close());

  Future<TrackingTripController> open() => TrackingClient.openWithTrips(
        owner: _owner,
        trackerAdapter: LeasedFakeTracker(device),
        repository: harness.repository,
        exportFileWriter: FakeExportFileWriter(),
        clock: () => harness.now,
      );

  Future<void> tapStop(TrackingTripController controller) async {
    device.tapNotification(NativeUserActionType.stop);
    for (var attempt = 0; attempt < 200; attempt += 1) {
      if (device.userAction == null) break;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(device.userAction, isNull);
    await pumpEventQueue();
  }

  Future<TripStatus> statusOf(TrackingTripController c, String tripId) async =>
      (await c.getTrip(tripId))!.status;

  test('Stop ends each day and leaves the Trip open', () async {
    final controller = await open();
    final changed = <String?>[];
    controller.trackHistoryEvents.listen((event) => changed.add(event.trackId));
    final started =
        await controller.startTrip(const TripStartRequest(routeId: 'valley'));
    final tripId = started.trip.id;
    changed.clear();

    await tapStop(controller);
    expect(await statusOf(controller, tripId), TripStatus.suspended);
    expect(
      (await controller.getTrack(started.leg.trackId))!.status,
      TrackStatus.completed,
    );
    expect(controller.currentSession.allowedActions.canStartNew, isTrue);
    expect(changed, contains(started.leg.trackId), reason: 'lists refresh');

    harness.now = harness.now.add(const Duration(hours: 14));
    final second = await controller.continueTrip(tripId);
    expect(second.disposition, TripContinueDisposition.createdLeg);
    expect(second.leg.legNumber, 2);
    await tapStop(controller);
    expect(await statusOf(controller, tripId), TripStatus.suspended);

    final completed = await controller.completeTrip(tripId);
    expect(completed.trip.status, TripStatus.completed);
    expect(completed.trip.legCount, 2);
    await controller.dispose();
  });

  test('Stop completes a route started on its own', () async {
    final controller = await open();
    final started = await controller.startNewTrack(
      const TrackStartRequest(owner: _owner, routeId: 'single'),
    );
    await tapStop(controller);
    expect(await statusOf(controller, started.trackId), TripStatus.completed);

    // Continued later, the same journey has become a Trip.
    final continued = await controller.continueTrip(
      started.trackId,
      confirmCompletedTripContinuation: true,
    );
    expect(continued.leg.legNumber, 2);
    await tapStop(controller);
    expect(await statusOf(controller, started.trackId), TripStatus.suspended);
    await controller.dispose();
  });

  test('the phone learns what its Stop does, so the button can say it',
      () async {
    final controller = await open();
    final day =
        await controller.startTrip(const TripStartRequest(routeId: 'valley'));
    expect(device.stopEndsDay, isTrue, reason: 'a day of a Trip');
    await controller.pauseCurrentTrack(reason: 'lunch');
    device.killProcess();

    // Another start of the app says it again, with a resume and with new
    // settings: the phone takes what comes with them.
    final resumed = await open();
    await resumed.resumeCurrentTrack();
    expect(device.stopEndsDay, isTrue);
    device
      ..killProcess()
      ..restartService();
    final again = await open();
    await (again as TrackingConfigurationController).updateTrackingConfig(
      const TrackingConfig(androidNotificationText: 'On the way'),
    );
    expect(device.config!.androidNotificationText, 'On the way');
    expect(device.stopEndsDay, isTrue);
    await again.completeTrip(day.trip.id);

    await again.startNewTrack(
      const TrackStartRequest(owner: _owner, routeId: 'single'),
    );
    expect(device.stopEndsDay, isFalse, reason: 'a route on its own');
    await again.completeCurrentTrack();
    await again.dispose();
  });

  test('a Stop tapped while the app was dead ends the day once', () async {
    final first = await open();
    final started =
        await first.startTrip(const TripStartRequest(routeId: 'valley'));
    final tripId = started.trip.id;
    device.killProcess();
    // The service outlives Flutter, so the tap is all the app finds later.
    device
      ..trackId = null
      ..state = 'idle'
      ..userAction = PendingNativeUserAction(
        actionId: 'while-dead',
        trackId: started.leg.trackId,
        action: NativeUserActionType.stop,
        timestamp: harness.now,
        reason: 'notification_stopped',
      );
    final tap = device.userAction!;

    final reopened = await open();
    final suspended = (await reopened.getTrip(tripId))!;
    expect(suspended.status, TripStatus.suspended);

    // The acknowledgement was lost, so the phone reports the tap again.
    device.userAction = tap;
    final again = await open();
    expect(device.userAction, isNull);
    final trip = (await again.getTrip(tripId))!;
    expect(trip.status, TripStatus.suspended);
    expect(trip.lifecycleRevision, suspended.lifecycleRevision);
    await again.dispose();
  });
}
