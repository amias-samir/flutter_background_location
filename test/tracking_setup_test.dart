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
    this.isIPhone = false,
    this.precise = true,
    Set<TrackingReadinessAction>? allow,
  }) : allow = allow ?? TrackingReadinessAction.values.toSet();

  LocationPermissionLevel location;

  /// On iPhone a notification only tells that a recording has stopped.
  final bool isIPhone;
  bool precise;
  bool notification = false;
  bool notificationRefused = false;
  bool activity = false;
  final Set<TrackingReadinessAction> allow;
  final asked = <TrackingReadinessAction>[];

  TrackingPermissionState get state => TrackingPermissionState(
        platform: isIPhone ? 'ios' : 'android',
        location: location,
        locationServiceEnabled: true,
        preciseLocation: precise,
        canRequestPreciseLocation: !precise,
        activityRecognitionGranted: activity,
        notificationGranted: notification,
        notificationRequired: !isIPhone,
        // An iPhone asks once.
        notificationRequiresSettings: isIPhone && notificationRefused,
        canRequestBackground: location == LocationPermissionLevel.whileInUse,
      );

  TrackingPermissionState answer(TrackingReadinessAction action) {
    asked.add(action);
    final allowed = allow.contains(action);
    if (action == TrackingReadinessAction.requestNotification) {
      notificationRefused = !allowed;
    }
    if (allowed) {
      switch (action) {
        case TrackingReadinessAction.requestForegroundLocation:
          if (location == LocationPermissionLevel.denied) {
            location = LocationPermissionLevel.whileInUse;
          } else {
            precise = true;
          }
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
    _Phone phone, {
    TrackingPermissionState? permissions,
  }) async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final adapter =
        FakeTrackerAdapter(permissionState: permissions ?? phone.state)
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
        expect(phone.asked, isEmpty, reason: 'it comes before any question');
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

  test('without the explanation accepted, nothing is asked', () async {
    for (final location in <LocationPermissionLevel>[
      LocationPermissionLevel.denied,
      LocationPermissionLevel.whileInUse,
    ]) {
      final phone = _Phone(location: location);
      final (client, _) = await open(phone);
      final readiness = await client.prepareToRecord(
        explainBackground: () async => false,
      );
      expect(readiness.canStart, isFalse);
      expect(readiness.needsSettings, isFalse);
      expect(phone.asked, isEmpty);
    }
  });

  test('who allowed "while using" is told why the app needs more', () async {
    final phone = _Phone(location: LocationPermissionLevel.whileInUse);
    final (client, _) = await open(phone);
    var explained = 0;
    final readiness = await client.prepareToRecord(
      explainBackground: () {
        explained += 1;
        return true;
      },
    );
    expect(readiness.canStart, isTrue);
    expect(explained, 1);
    expect(
      phone.asked.first,
      TrackingReadinessAction.requestBackgroundLocation,
    );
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

  test('who chose the approximate location is offered the precise one',
      () async {
    final phone = _Phone(precise: false);
    final (client, _) = await open(phone);
    final readiness =
        await client.prepareToRecord(explainBackground: () => true);
    expect(readiness.canStart, isTrue);
    expect(phone.asked, <TrackingReadinessAction>[
      TrackingReadinessAction.requestForegroundLocation,
      TrackingReadinessAction.requestBackgroundLocation,
      TrackingReadinessAction.requestForegroundLocation,
      TrackingReadinessAction.requestNotification,
      TrackingReadinessAction.requestActivityRecognition,
    ]);
  });

  group('on iPhone', () {
    test('notifications are asked once, before Motion & Fitness', () async {
      final phone = _Phone(isIPhone: true);
      final (client, _) = await open(phone);
      final readiness =
          await client.prepareToRecord(explainBackground: () => true);
      expect(readiness.canStart, isTrue);
      expect(readiness.issues, isEmpty);
      expect(phone.asked, <TrackingReadinessAction>[
        TrackingReadinessAction.requestForegroundLocation,
        TrackingReadinessAction.requestBackgroundLocation,
        TrackingReadinessAction.requestNotification,
        TrackingReadinessAction.requestActivityRecognition,
      ]);
    });

    test('refused notifications block nothing and setup goes on', () async {
      final phone = _Phone(
        isIPhone: true,
        allow: TrackingReadinessAction.values.toSet()
          ..remove(TrackingReadinessAction.requestNotification),
      );
      final (client, _) = await open(phone);
      final readiness =
          await client.prepareToRecord(explainBackground: () => true);
      expect(readiness.canStart, isTrue);
      expect(
        phone.asked.last,
        TrackingReadinessAction.requestActivityRecognition,
        reason: 'steps are asked for although notifications were refused',
      );
      expect(phone.activity, isTrue);
      expect(
        readiness.issues.map((issue) => (issue.code, issue.blocking)),
        <(String, bool)>[('notification_permission_requires_settings', false)],
      );
      await pumpEventQueue();
      final actions = client.currentSession.allowedActions;
      expect(actions.canStartNew, isTrue);
      expect(actions.needsSetup, isFalse);

      phone.asked.clear();
      await client.prepareToRecord(explainBackground: () => true);
      expect(phone.asked, isEmpty, reason: 'a no is an answer');
    });

    test('notifications are asked also when steps are not', () async {
      final phone = _Phone(isIPhone: true);
      final (client, _) = await open(phone);
      final readiness = await client.prepareToRecord(
        explainBackground: () => true,
        askForActivity: false,
      );
      expect(readiness.canStart, isTrue);
      expect(
        phone.asked.last,
        TrackingReadinessAction.requestNotification,
      );
      expect(phone.activity, isFalse);
    });
  });

  test('battery use set to Restricted blocks a start and leads to settings',
      () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final adapter = FakeTrackerAdapter(
      permissionState: TrackingPermissionState.fromMap(<Object?, Object?>{
        'platform': 'android',
        'location': 'always',
        'locationServiceEnabled': true,
        'preciseLocation': true,
        'activityRecognitionGranted': true,
        'notificationGranted': true,
        'backgroundRestricted': true,
      }),
    );
    final client = await TrackingClient.open(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: adapter,
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(client.dispose);
    final readiness =
        await client.prepareToRecord(explainBackground: () => true);
    expect(readiness.canStart, isFalse);
    expect(readiness.issues.single.code, 'background_restricted');
    expect(readiness.needsSettings, isTrue);
    await client.openSetupSettings();
    expect(adapter.calls.last.method, 'openAppSettings');
  });

  test('Background App Refresh off is a hint that asks for nothing', () async {
    final phone = _Phone(isIPhone: true);
    final (client, _) = await open(
      phone,
      permissions: TrackingPermissionState.fromMap(<Object?, Object?>{
        'platform': 'ios',
        'location': 'always',
        'locationServiceEnabled': true,
        'preciseLocation': true,
        'activityRecognitionGranted': true,
        'notificationGranted': true,
        'notificationRequired': false,
        'backgroundRefreshAvailable': false,
      }),
    );
    final readiness =
        await client.prepareToRecord(explainBackground: () => true);
    expect(readiness.canStart, isTrue);
    expect(
      readiness.issues.map((issue) => (issue.code, issue.blocking)),
      <(String, bool)>[('background_refresh_off', false)],
    );
    expect(phone.asked, isEmpty);

    final report =
        await (client as TrackingDiagnosticsController).runSetupDoctor();
    expect(report.passed, isTrue);
    expect(
      report.findings
          .where((finding) => finding.applicable && !finding.passed)
          .map((finding) => finding.code),
      <String>['background_refresh'],
    );
    // iPhones before this version and Android say nothing about it.
    expect(
      TrackingPermissionState.fromMap(const <Object?, Object?>{})
          .backgroundRefreshAvailable,
      isTrue,
    );
  });

  test('a waiting recording leads to the setting it waits for', () async {
    final tracking = FakeTrackingController(owner: _owner);
    addTearDown(tracking.dispose);
    await tracking.startNewTrack(const TrackStartRequest(owner: _owner));
    Future<Object?> opened(String blocker) async {
      tracking.setCaptureBlocker(blocker);
      expect(tracking.currentSession.isRecordingNow, isFalse);
      expect(tracking.currentStatus.lifecycle, TrackerLifecycle.tracking);
      await tracking.openSetupSettings();
      return tracking.calls.last.arguments['destination'];
    }

    expect(
      await opened(CaptureBlocker.locationServicesDisabled),
      TrackingSettingsDestination.locationServices.name,
    );
    for (final blocker in <String>[
      CaptureBlocker.foregroundLocationRequired,
      CaptureBlocker.preciseLocationRequired,
    ]) {
      expect(
        await opened(blocker),
        TrackingSettingsDestination.application.name,
      );
    }
    tracking.setCaptureBlocker(null);
    expect(tracking.currentSession.isRecordingNow, isTrue);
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

  group('the setup check', () {
    Future<TrackingDoctorReport> check(
      TrackingPermissionState permissions,
    ) async {
      final (client, _) = await open(_Phone(), permissions: permissions);
      return (client as TrackingDiagnosticsController).runSetupDoctor();
    }

    Iterable<String> missing(TrackingDoctorReport report) => report.findings
        .where((finding) => finding.applicable && !finding.passed)
        .map((finding) => finding.code);

    test('names only what is missing', () async {
      final report = await check(
        const TrackingPermissionState(
          platform: 'android',
          location: LocationPermissionLevel.always,
          locationServiceEnabled: true,
          activityRecognitionGranted: true,
          notificationGranted: false,
          backgroundRestricted: true,
        ),
      );
      expect(report.passed, isFalse);
      expect(
        missing(report),
        <String>['notification_permission', 'background_restricted'],
      );
    });

    test('counts what only makes recording better as a hint', () async {
      final report = await check(
        const TrackingPermissionState(
          platform: 'ios',
          location: LocationPermissionLevel.always,
          locationServiceEnabled: true,
          notificationGranted: false,
          notificationRequired: false,
        ),
      );
      expect(report.passed, isTrue);
      expect(
        missing(report),
        <String>['notification_permission', 'activity_recognition'],
      );
    });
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
