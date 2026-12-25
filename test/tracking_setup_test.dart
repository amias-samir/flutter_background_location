import 'package:flutter/widgets.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_support.dart';

// UX-1, DX-1: a fresh install gets from "denied" to "recording" with one call,
// and every refusal ends with an answer the host can show.

const _owner = TrackingOwner(userId: 'user', organizationId: 'org');

/// The permissions of one phone; a step grants what [allow] says.
final class _Phone {
  _Phone({
    this.location = LocationPermissionLevel.denied,
    Set<TrackingReadinessAction>? allow,
  }) : allow = allow ?? TrackingReadinessAction.values.toSet();

  LocationPermissionLevel location;
  bool notification = false;
  bool activity = false;
  final Set<TrackingReadinessAction> allow;
  final asked = <TrackingReadinessAction>[];

  TrackingPermissionState get state => TrackingPermissionState(
        platform: 'android',
        location: location,
        locationServiceEnabled: true,
        activityRecognitionGranted: activity,
        notificationGranted: notification,
        canRequestBackground: location == LocationPermissionLevel.whileInUse,
      );

  TrackingPermissionState answer(TrackingReadinessAction action) {
    asked.add(action);
    if (allow.contains(action)) {
      switch (action) {
        case TrackingReadinessAction.requestForegroundLocation:
          location = LocationPermissionLevel.whileInUse;
        case TrackingReadinessAction.requestBackgroundLocation:
          location = LocationPermissionLevel.always;
        case TrackingReadinessAction.requestNotification:
          notification = true;
        case TrackingReadinessAction.requestActivityRecognition:
          activity = true;
        default:
          break;
      }
    }
    return state;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<(TrackingTripController, FakeTrackerAdapter)> open(
      _Phone phone) async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final adapter = FakeTrackerAdapter(permissionState: phone.state)
      ..onPermissionStep = phone.answer;
    final client = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: adapter,
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(client.dispose);
    return (client, adapter);
  }

  test('one call takes a fresh install to recording', () async {
    final phone = _Phone();
    final (client, _) = await open(phone);
    final actions = client.currentSession.allowedActions;
    expect(actions.canStartNew, isFalse);
    expect(actions.needsSetup, isTrue, reason: 'Start is not a dead end');

    var explained = 0;
    final readiness = await client.prepareToRecord(
      explainBackground: () {
        explained += 1;
        return true;
      },
    );
    expect(readiness.canStart, isTrue);
    expect(explained, 1);
    expect(phone.asked, <TrackingReadinessAction>[
      TrackingReadinessAction.requestForegroundLocation,
      TrackingReadinessAction.requestBackgroundLocation,
      TrackingReadinessAction.requestNotification,
      TrackingReadinessAction.requestActivityRecognition,
    ]);

    await pumpEventQueue();
    expect(client.currentSession.allowedActions.needsSetup, isFalse);
    expect(client.currentSession.allowedActions.canStartNew, isTrue);
    final started = await client.startTrip(
      const TripStartRequest(routeId: 'first-route'),
    );
    expect(started.leg.trackId, isNotEmpty);
    await client.completeTrip(started.trip.id);
  });

  test('a refused permission is asked once per call and named', () async {
    final phone = _Phone(allow: <TrackingReadinessAction>{});
    final (client, _) = await open(phone);
    final readiness =
        await client.prepareToRecord(explainBackground: () => true);
    expect(readiness.canStart, isFalse);
    expect(
      readiness.nextAction,
      TrackingReadinessAction.requestForegroundLocation,
    );
    expect(phone.asked, hasLength(1));
  });

  test('without the explanation accepted, background is never asked', () async {
    final phone = _Phone();
    final (client, _) = await open(phone);
    final readiness = await client.prepareToRecord(
      explainBackground: () async => false,
    );
    expect(readiness.canStart, isFalse);
    expect(
      readiness.nextAction,
      TrackingReadinessAction.explainBackgroundLocation,
    );
    expect(phone.asked, <TrackingReadinessAction>[
      TrackingReadinessAction.requestForegroundLocation,
    ]);
  });

  test('refused steps recognition does not stop recording', () async {
    final phone = _Phone(
      allow: TrackingReadinessAction.values.toSet()
        ..remove(TrackingReadinessAction.requestActivityRecognition),
    );
    final (client, _) = await open(phone);
    final readiness =
        await client.prepareToRecord(explainBackground: () => true);
    expect(readiness.canStart, isTrue);

    phone.asked.clear();
    await client.prepareToRecord(
      explainBackground: () => true,
      askForActivity: false,
    );
    expect(phone.asked, isEmpty);
  });

  test('a permission denied for good leads to settings', () async {
    final phone = _Phone(location: LocationPermissionLevel.deniedForever);
    final (client, adapter) = await open(phone);
    final readiness =
        await client.prepareToRecord(explainBackground: () => true);
    expect(phone.asked, isEmpty, reason: 'the system would show nothing');
    expect(readiness.needsSettings, isTrue);
    await client.openSetupSettings();
    expect(adapter.calls.last.method, 'openAppSettings');
  });

  test('a notification permission denied for good leads to settings', () async {
    final adapterState = TrackingPermissionState.fromMap(<Object?, Object?>{
      'platform': 'android',
      'location': 'always',
      'locationServiceEnabled': true,
      'notificationGranted': false,
      'notificationRequiresSettings': true,
      'activityRequiresSettings': true,
    });
    final harness = RepositoryHarness();
    await harness.initialize();
    final client = await TrackingClient.open(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: FakeTrackerAdapter(permissionState: adapterState),
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(client.dispose);
    final readiness = await client.checkReadiness();
    expect(readiness.needsSettings, isTrue);
    expect(
      readiness.issues.map((issue) => issue.code),
      <String>[
        'notification_permission_requires_settings',
        'activity_recognition_requires_settings',
      ],
    );
  });

  test('coming back from settings refreshes the session by itself', () async {
    final phone = _Phone(location: LocationPermissionLevel.deniedForever);
    final (client, adapter) = await open(phone);
    expect(client.currentSession.allowedActions.canStartNew, isFalse);

    adapter.permissionState = FakeTrackerAdapter.fullyReadyPermissionState;
    final ready = client.sessionStream.firstWhere(
      (session) => session.allowedActions.canStartNew,
    );
    for (final state in <AppLifecycleState>[
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(state);
    }
    await ready.timeout(const Duration(seconds: 2));
  });
}
