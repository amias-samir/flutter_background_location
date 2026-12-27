import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

const _owner = TrackingOwner(userId: 'user', organizationId: 'org');

/// One phone with an app on it: the real client or the public fake.
final class _App {
  _App(this.controller, this._harness, this._tracker);

  static Future<_App> real() async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final tracker = LeasedFakeTracker(FakeNativeDevice());
    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: tracker,
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    return _App(controller, harness, tracker);
  }

  static Future<_App> fake() async {
    final harness = RepositoryHarness();
    return _App(
      FakeTrackingTripController(owner: _owner, clock: () => harness.now),
      harness,
      null,
    );
  }

  final TrackingTripController controller;
  final RepositoryHarness _harness;
  final LeasedFakeTracker? _tracker;

  Future<void> close() async {
    if (controller.currentSession.allowedActions.canPause) {
      await controller.pauseCurrentTrack();
    }
    await controller.dispose();
  }

  void later() => _harness.now = _harness.now.add(const Duration(hours: 1));

  /// The user takes the location permission away.
  void forbidLocation() {
    const permissions = TrackingPermissionFixtures.notDetermined;
    _tracker?.permissionState = permissions;
    if (controller case final FakeTrackingTripController fake) {
      fake.setReadiness(
        TrackingReadiness(
          revision: 2,
          permissions: permissions,
          capabilities: FakeTrackerAdapter.fullySupportedCapabilityReport,
          issues: const <TrackingReadinessIssue>[
            TrackingReadinessIssue(
              code: 'foreground_location_required',
              action: TrackingReadinessAction.requestForegroundLocation,
              blocking: true,
            ),
          ],
          nextAction: TrackingReadinessAction.requestForegroundLocation,
        ),
      );
    }
  }

  Future<String> start(String routeId) async {
    later();
    final started =
        await controller.startTrip(TripStartRequest(routeId: routeId));
    return started.trip.id;
  }

  /// The route the app shows, and what it does.
  Future<(String?, TrackerLifecycle)> current() async {
    await Future<void>.delayed(Duration.zero);
    final session = controller.currentSession;
    final track = session.currentTrack;
    final trips = await controller
        .listTripPage(const TripQuery(owner: _owner, limit: 100));
    return (
      trips.items
          .where((trip) => trip.currentLegTrackId == track?.id)
          .firstOrNull
          ?.id,
      session.status.lifecycle,
    );
  }
}

/// Widget tests of an app run against the fake: it must accept and refuse
/// what the real client does, with the same codes.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Matcher refused<T extends TrackingException>(String code) => throwsA(
        isA<T>().having((error) => error.code, 'code', code),
      );

  for (final (name, open) in <(String, Future<_App> Function())>[
    ('the real client', _App.real),
    ('the fake', _App.fake),
  ]) {
    group(name, () {
      late _App app;
      late TrackingTripController controller;
      setUp(() async {
        app = await open();
        controller = app.controller;
        addTearDown(app.close);
      });

      test('continues no Trip while another one records', () async {
        final first = await app.start('first');
        await controller.endCurrentDay();
        final second = await app.start('second');
        await expectLater(
          controller.continueTrip(first),
          refused<TrackingTripException>('active_trip_conflict'),
        );
        expect(await app.current(), (second, TrackerLifecycle.tracking));
        expect((await controller.getTrip(first))!.legCount, 1);

        await controller.pauseCurrentTrack();
        app.later();
        final continued = await controller.continueTrip(first);
        expect(continued.disposition, TripContinueDisposition.createdLeg);
        expect(await app.current(), (first, TrackerLifecycle.tracking));

        // The other one is paused; it cannot go on or end meanwhile.
        for (final command in <Future<Object> Function()>[
          () => controller.continueTrip(second),
          () => controller.completeTrip(second),
        ]) {
          await expectLater(
            command(),
            refused<TrackingTripException>('active_trip_conflict'),
          );
        }
        expect(await app.current(), (first, TrackerLifecycle.tracking));
        expect(
          (await controller.getTrip(second))!.status,
          TripStatus.suspended,
        );
      });

      test('goes on with the Trip it was asked for', () async {
        final first = await app.start('first');
        await controller.endCurrentDay();
        final second = await app.start('second');
        await controller.pauseCurrentTrack();
        app.later();
        await controller.continueTrip(first);
        app.later();
        await controller.pauseCurrentTrack();
        expect(await app.current(), (first, TrackerLifecycle.paused));

        app.later();
        final resumed = await controller.continueTrip(second);
        expect(
          resumed.disposition,
          TripContinueDisposition.resumedInterruptedLeg,
        );
        expect(await app.current(), (second, TrackerLifecycle.tracking));
        final completed = await controller.completeTrip(second);
        expect(completed.trip.status, TripStatus.completed);
        expect(await app.current(), (first, TrackerLifecycle.paused));
        final last = await controller.completeTrip(first);
        expect(last.trip.legCount, 2);
        expect(await app.current(), (null, TrackerLifecycle.idle));
      });

      test('refuses every start without a permission', () async {
        final trip = await app.start('first');
        await controller.pauseCurrentTrack();
        app.forbidLocation();
        for (final command in <Future<Object> Function()>[
          controller.resumeCurrentTrack,
          () => controller.continueTrip(trip),
          () => controller.startNewTrack(
                const TrackStartRequest(owner: _owner),
              ),
          () => controller.startOrRecoverTrack(
                const TrackStartRequest(owner: _owner),
              ),
        ]) {
          await expectLater(
            command(),
            refused<TrackingNotReadyException>('not_ready'),
          );
        }
        expect(await app.current(), (trip, TrackerLifecycle.paused));
        await controller.completeTrip(trip);
        await expectLater(
          controller.startTrip(const TripStartRequest(routeId: 'second')),
          refused<TrackingNotReadyException>('not_ready'),
        );
      });

      test('resumes what is open, once', () async {
        await expectLater(
          controller.resumeCurrentTrack(),
          refused<TrackingConflictException>('no_resumable_track'),
        );
        await app.start('first');
        expect(
          (await controller.resumeCurrentTrack()).disposition,
          TrackStartDisposition.reusedActive,
        );
        await controller.pauseCurrentTrack();
        await expectLater(
          controller.startNewTrack(const TrackStartRequest(owner: _owner)),
          refused<TrackingConflictException>('active_track_conflict'),
        );
        expect(
          (await controller.resumeCurrentTrack()).disposition,
          TrackStartDisposition.resumedPaused,
        );
      });

      test('lists the history page by page', () async {
        final trips = <String>[
          for (var number = 1; number <= 5; number += 1)
            await () async {
              final trip = await app.start('route $number');
              if (number < 5) await controller.completeTrip(trip);
              return trip;
            }(),
        ];
        Future<List<List<String>>> pages(
          Future<(Iterable<String>, String?)> Function(String? cursor) load,
        ) async {
          final result = <List<String>>[];
          String? cursor;
          do {
            final (ids, next) = await load(cursor);
            result.add(<String>[
              for (final id in ids) '${trips.indexOf(id) + 1}',
            ]);
            cursor = next;
          } while (cursor != null && result.length < 9);
          return result;
        }

        Future<List<List<String>>> tracks({
          Set<TrackStatus> statuses = const <TrackStatus>{},
        }) =>
            pages((cursor) async {
              final page = await controller.listTrackPage(
                TrackQuery(limit: 2, cursor: cursor, statuses: statuses),
              );
              expect(page.hasMore, page.nextCursor != null);
              return (page.items.map((track) => track.id), page.nextCursor);
            });
        expect(await tracks(), <List<String>>[
          <String>['5', '4'],
          <String>['3', '2'],
          <String>['1'],
        ]);
        expect(
          await tracks(statuses: const <TrackStatus>{TrackStatus.completed}),
          <List<String>>[
            <String>['4', '3'],
            <String>['2', '1'],
          ],
        );
        expect(
          await pages((cursor) async {
            final page = await controller.listTripPage(
              TripQuery(owner: _owner, limit: 2, cursor: cursor),
            );
            return (page.items.map((trip) => trip.id), page.nextCursor);
          }),
          <List<String>>[
            <String>['5', '4'],
            <String>['3', '2'],
            <String>['1'],
          ],
        );
      });
    });
  }
}
