import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('public fake supports the complete host lifecycle', () async {
    final now = DateTime.utc(2026, 8, 25, 10);
    final owner = TrackingOwner(userId: 'user', organizationId: 'org');
    final controller = FakeTrackingController(owner: owner, clock: () => now);

    expect((await controller.checkReadiness()).canStart, isTrue);
    final started = await controller.startNewTrack(
      TrackStartRequest(owner: owner, routeId: 'morning route'),
    );
    controller.emitPoint(latitude: 27.7172, longitude: 85.3240);
    expect(controller.currentSession.allowedActions.canPause, isTrue);

    await controller.pauseCurrentTrack();
    expect(controller.currentSession.allowedActions.canResume, isTrue);
    await controller.resumeCurrentTrack();
    await controller.completeCurrentTrack();

    final route = await controller.getTrack(started.trackId);
    expect(route?.status, TrackStatus.completed);
    expect((await controller.loadTrackBundle(started.trackId)).segments,
        isNotEmpty);
    expect(
      controller.calls.map((call) => call.method),
      containsAllInOrder(<String>[
        'checkReadiness',
        'startNewTrack',
        'pause',
        'resume',
        'complete',
      ]),
    );

    await controller.dispose();
  });

  test('public fake answers permission requests during setup', () async {
    TrackingReadiness needs(TrackingReadinessAction? action) =>
        TrackingReadiness(
          revision: 1,
          permissions: action == null
              ? FakeTrackerAdapter.fullyReadyPermissionState
              : TrackingPermissionFixtures.notDetermined,
          capabilities: FakeTrackerAdapter.fullySupportedCapabilityReport,
          issues: <TrackingReadinessIssue>[
            if (action != null)
              TrackingReadinessIssue(
                code: action.name,
                action: action,
                blocking: true,
              ),
          ],
          nextAction: action ?? TrackingReadinessAction.none,
        );
    final controller = FakeTrackingController(
      owner: const TrackingOwner(userId: 'user', organizationId: 'org'),
      readiness: needs(TrackingReadinessAction.requestForegroundLocation),
    );
    addTearDown(controller.dispose);

    // Without answers a request changes nothing, like a user who refuses.
    expect((await controller.requestNextPermission()).canStart, isFalse);

    final asked = <TrackingReadinessAction>[];
    controller.onSetupStep = (step) {
      asked.add(step);
      return needs(
        step == TrackingReadinessAction.requestForegroundLocation
            ? TrackingReadinessAction.requestNotification
            : null,
      );
    };
    expect((await controller.requestNextPermission()).canStart, isFalse);
    expect((await controller.requestNextPermission()).canStart, isTrue);
    expect(asked, <TrackingReadinessAction>[
      TrackingReadinessAction.requestForegroundLocation,
      TrackingReadinessAction.requestNotification,
    ]);
    expect(controller.currentSession.allowedActions.canStartNew, isTrue);
  });

  test('public Trip fake follows a journey over several days', () async {
    var now = DateTime.utc(2026, 8, 25, 8);
    const owner = TrackingOwner(userId: 'user', organizationId: 'org');
    final controller =
        FakeTrackingTripController(owner: owner, clock: () => now);
    Matcher refuses(String code) => throwsA(
          isA<TrackingException>().having((error) => error.code, 'code', code),
        );
    Future<List<TripStatus>> open() async => <TripStatus>[
          for (final trip in (await controller.listTripPage(
            const TripQuery(
              owner: owner,
              statuses: <TripStatus>{TripStatus.active, TripStatus.suspended},
            ),
          ))
              .items)
            trip.status,
        ];

    final first = await controller.startTrip(
      const TripStartRequest(
        routeId: 'valley',
        routePresentation: MultiDayRoutePresentation.connectDailyLegs,
      ),
    );
    final tripId = first.trip.id;
    controller
      ..emitPoint(latitude: 27.7, longitude: 85.3)
      ..emitPoint(latitude: 27.701, longitude: 85.3);
    expect(await open(), <TripStatus>[TripStatus.active]);
    await controller.pauseCurrentTrack();
    expect(await open(), <TripStatus>[TripStatus.suspended]);
    expect(
      (await controller.continueTrip(tripId)).disposition,
      TripContinueDisposition.resumedInterruptedLeg,
    );

    // A paused day can end without going on first.
    now = now.add(const Duration(hours: 9));
    await controller.pauseCurrentTrack();
    final ended = await controller.endCurrentDay();
    await expectLater(controller.endCurrentDay(), refuses('trip_not_active'));
    expect(ended.trip.status, TripStatus.suspended);
    expect(ended.trip.isContinuable, isTrue);
    expect(controller.currentSession.allowedActions.canStartNew, isTrue);
    await expectLater(
      controller.deleteTrip(tripId),
      refuses('trip_not_terminal'),
    );

    now = now.add(const Duration(hours: 15));
    final second = await controller.continueTrip(tripId);
    expect(second.disposition, TripContinueDisposition.createdLeg);
    expect(second.leg.legNumber, 2);
    expect(second.trip.routeId, first.trip.routeId);
    controller
      ..emitPoint(latitude: 27.702, longitude: 85.3)
      ..emitPoint(latitude: 27.703, longitude: 85.3);
    final completed = await controller.completeTrip(tripId);
    expect(completed.trip.status, TripStatus.completed);
    expect(completed.trip.acceptedPointCount, 4);
    await expectLater(
      controller.continueTrip(tripId),
      refuses('completed_trip_confirmation_required'),
    );

    final report = await controller.assembleTripRouteGeometry(tripId);
    expect(report.inferredConnectorCount, 1);
    final export = await controller.exportTrip(
      tripId: tripId,
      format: TrackExportFormat.gpx,
    );
    expect(export.pointCount, 4);
    await expectLater(
      controller.deleteTrack(second.leg.trackId),
      refuses('track_is_trip_leg'),
    );
    await controller.deleteTrip(tripId);
    expect(await controller.getTrip(tripId), isNull);

    // A route started on its own is a Trip of one day, as on a phone.
    final single =
        await controller.startNewTrack(const TrackStartRequest(owner: owner));
    await controller.completeCurrentTrack();
    expect(
      (await controller.getTrip(single.trackId))!.status,
      TripStatus.completed,
    );
    await controller.dispose();
  });

  test('fake adapter records read-only readiness without prompting', () async {
    final adapter = FakeTrackerAdapter();
    await adapter.initialize();
    await adapter.permissions();
    expect(
      adapter.calls
          .where((call) => call.method == 'permissions')
          .single
          .arguments,
      <String, Object?>{'request': false},
    );
    await adapter.dispose();
  });

  test('deterministic clock advances wall and monotonic time together', () {
    final clock = DeterministicTrackingClock(
      initialTime: DateTime.utc(2026),
      initialMonotonicNanos: 100,
    );

    clock.advance(const Duration(milliseconds: 2));

    expect(clock(), DateTime.utc(2026).add(const Duration(milliseconds: 2)));
    expect(clock.monotonicNanos(), 2000100);
  });

  test('synthetic producer and native fault schedule are deterministic',
      () async {
    final adapter = FakeTrackerAdapter();
    final locations = <LocationSample>[];
    final subscription = adapter.locationStream.listen(locations.add);
    SyntheticTrackingRoute.walking(pointCount: 3).emitTo(adapter);
    await Future<void>.delayed(Duration.zero);
    expect(locations.map((sample) => sample.eventId),
        <String>['synthetic-0', 'synthetic-1', 'synthetic-2']);

    adapter.failures['start'] = const TrackingNativeException(
      code: 'injected_start_failure',
      message: 'Injected by host test.',
    );
    await expectLater(
      adapter.start(trackId: 'track', config: const TrackingConfig()),
      throwsA(isA<TrackingNativeException>()),
    );
    await subscription.cancel();
    await adapter.dispose();
  });

  test('fake route bundle preserves separate pause/resume segments', () async {
    const owner = TrackingOwner(userId: 'user', organizationId: 'org');
    final controller = FakeTrackingController(owner: owner);
    final started = await controller.startNewTrack(
      const TrackStartRequest(owner: owner),
    );
    controller.emitPoint(latitude: 0, longitude: 0);
    await controller.pauseCurrentTrack();
    await controller.resumeCurrentTrack();
    controller.emitPoint(latitude: 10, longitude: 10);
    await controller.completeCurrentTrack();

    final bundle = await controller.loadTrackBundle(started.trackId);
    expect(bundle.segments, hasLength(2));
    expect(bundle.segments.first.points.single.latitude, 0);
    expect(bundle.segments.last.points.single.latitude, 10);
    await controller.dispose();
  });
}
