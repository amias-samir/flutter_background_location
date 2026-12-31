import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

const _owner = TrackingOwner(userId: 'user', organizationId: 'org');

List<Object> _all(Tracking tracking) => <Object>[
      tracking.summaries,
      tracking.maps,
      tracking.stops,
      tracking.exports,
      tracking.managedExports,
      tracking.exportFiles,
      tracking.privacy,
      tracking.storage,
      tracking.diagnostics,
      tracking.quality,
      tracking.geometry,
      tracking.liveConfig,
    ];

void main() {
  test('an opened controller has every feature by name', () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final tracking = await TrackingClient.open(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: LeasedFakeTracker(FakeNativeDevice()),
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(tracking.dispose);

    expect(_all(tracking), everyElement(same(tracking)));
  });

  test('the test fakes have the same features', () {
    expect(_all(FakeTrackingController(owner: _owner)), hasLength(12));
    expect(_all(FakeTrackingTripController(owner: _owner)), hasLength(12));
  });

  test('a fake returns what the test sets', () async {
    final fake = FakeTrackingTripController(owner: _owner);
    addTearDown(fake.dispose);
    final trip =
        (await fake.startTrip(const TripStartRequest(routeId: 'trip'))).trip.id;
    fake.emitPoint(latitude: 0.1, longitude: 0.1);
    fake.emitPoint(latitude: 0.2, longitude: 0.2);
    fake.setTrackStops(trip, <TrackStop>[
      TrackStop(
        id: 'stop',
        trackId: trip,
        segmentId: 'segment',
        kind: TrackStopKind.dwell,
        latitude: 0.1,
        longitude: 0.1,
        centreSigmaMeters: 2,
        radiusMeters: 25,
        startedAt: DateTime.utc(2026),
        lastSeenAt: DateTime.utc(2026, 1, 1, 0, 9),
        endedAt: DateTime.utc(2026, 1, 1, 0, 10),
        evidenceCount: 40,
        qualityPolicyVersion: 5,
      ),
    ]);
    final health = expectLater(
      fake.diagnostics.healthStream,
      emits(
        isA<TrackingHealthSnapshot>()
            .having((health) => health.healthy, 'healthy', isFalse),
      ),
    );
    fake.setHealthIssues(const <TrackingHealthIssue>[
      TrackingHealthIssue(code: 'storage_full', blocking: true),
    ]);
    await health;

    final map = await fake.maps.loadTripMap(trip);
    expect(map.stops, hasLength(1));
    expect(map.geometry.parts.single.points, hasLength(2));
    final summary = await fake.summaries.tripSummary(trip);
    expect(summary.stopCount, 1);
    expect(summary.stopped, const Duration(minutes: 10));

    await fake.completeTrip(trip);
    final operation = await fake.exports.exportTrackV2(
      TrackExportRequest(trackId: trip, format: TrackExportFormat.gpx),
    );
    final exported = await operation.result;
    expect(exported.pointCount, 2);
    final share = await fake.exports.prepareExportForSharing(exported);
    expect(share.path, isNotEmpty);
    expect(await fake.managedExports.listManagedExports(trip), hasLength(1));
    await fake.managedExports.deleteManagedExport(exported.managedExportId);
    await expectLater(
      fake.exports.prepareExportForSharing(exported),
      throwsA(isA<TrackingExportException>()),
    );
  });

  test('a controller without a feature names what it lacks', () {
    // The classic client binds no owner, so it offers no summaries.
    expect(
      () => TrackingClient().summaries,
      throwsA(
        isA<UnsupportedError>().having(
          (error) => error.message,
          'message',
          contains('TrackingSummaryController'),
        ),
      ),
    );
  });
}
