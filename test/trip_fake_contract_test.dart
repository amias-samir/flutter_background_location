import 'dart:async';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

const _owner = TrackingOwner(userId: 'user', organizationId: 'org');

final class _Folders extends PathProviderPlatform {
  _Folders(this.root);

  final Directory root;

  @override
  Future<String?> getTemporaryPath() async => root.path;

  @override
  Future<String?> getDownloadsPath() async => root.path;

  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;
}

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

  DateTime get now => _harness.now;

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
        final root = await Directory.systemTemp.createTemp('trip_contract');
        addTearDown(() => root.delete(recursive: true));
        final phoneFolders = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Folders(root);
        addTearDown(() => PathProviderPlatform.instance = phoneFolders);
        app = await open();
        controller = app.controller;
        addTearDown(app.close);
      });

      test('shows the Trip, its day and the buttons of the moment', () async {
        // Trip, day, between days; End day, Continue, Complete Trip.
        Future<(String?, int?, bool?, bool, bool, bool)> shown() async {
          await Future<void>.delayed(Duration.zero);
          final session = controller.currentSession;
          final trip = session.currentTrip;
          final actions = session.allowedActions;
          return (
            trip?.routeId?.split('_').first,
            trip?.dayNumber,
            trip?.isBetweenDays,
            actions.canEndDay,
            actions.canContinueTrip,
            actions.canCompleteTrip,
          );
        }

        const none = (null, null, null, false, false, false);
        expect(await shown(), none);

        final tour = await app.start('Tour');
        const dayOne = ('Tour', 1, false, true, false, true);
        expect(await shown(), dayOne);
        expect(controller.currentSession.currentTrip!.id, tour);
        await controller.pauseCurrentTrack();
        expect(await shown(), dayOne, reason: 'a paused day can end');
        await controller.resumeCurrentTrack();
        expect(await shown(), dayOne);

        await controller.endCurrentDay();
        expect(await shown(), ('Tour', 1, true, false, true, true));
        app.later();
        await controller.continueTrip(tour);
        expect(await shown(), ('Tour', 2, false, true, false, true));
        await controller.endCurrentDay();

        // Another Trip meanwhile, then the one still open again.
        final errand = await app.start('Errand');
        expect(await shown(), ('Errand', 1, false, true, false, true));
        await controller.completeTrip(errand);
        expect(await shown(), ('Tour', 2, true, false, true, true));
        await controller.completeTrip(tour);
        expect(await shown(), none);

        // A route of its own has no day to end.
        app.later();
        await controller.startNewTrack(const TrackStartRequest(owner: _owner));
        expect(await shown(), none);
        await controller.completeCurrentTrack();
        expect(await shown(), none);
      });

      test('forgets a Trip whose only day was aborted or erased', () async {
        await app.start('Aborted');
        await controller.privacy.abortCurrentTrack(
          const AbortTrackRequest(),
        );
        expect(controller.currentSession.currentTrip, isNull);

        final erased = await app.start('Erased');
        await controller.endCurrentDay();
        expect(controller.currentSession.currentTrip?.id, erased);
        await controller.privacy.eraseTrackEverywhere(
          EraseTrackRequest(trackId: erased, confirmed: true),
        );
        expect(controller.currentSession.currentTrip, isNull);
      });

      test('a request that names no account is the account\'s own', () async {
        // As the README writes them, in an app that was opened for an account.
        final started = await controller.startNewTrack(
          const TrackStartRequest(routeId: 'Walk'),
        );
        expect(
          _owner.owns((await controller.getTrack(started.trackId))!),
          isTrue,
        );
        expect(
          (await controller.listTripPage(const TripQuery())).items,
          hasLength(1),
        );
        await controller.pauseCurrentTrack();
        expect(
          (await controller.startOrRecoverTrack(const TrackStartRequest()))
              .trackId,
          started.trackId,
        );
        // Another account is still refused.
        const other = TrackingOwner(userId: 'other', organizationId: 'org');
        await expectLater(
          controller.startOrRecoverTrack(const TrackStartRequest(owner: other)),
          refused<TrackingOwnershipException>('owner_scope_conflict'),
        );
        await expectLater(
          controller.listTripPage(const TripQuery(owner: other)),
          refused<TrackingOwnershipException>('owner_scope_conflict'),
        );
        // The call of 1.x names its account, and must name this one.
        await expectLater(
          controller.startTrack(userId: 'local', organizationId: 'local'),
          refused<TrackingOwnershipException>('owner_scope_conflict'),
        );
      });

      test('keeps the Trips of another account to itself', () async {
        await app.start('Private');
        await controller.endCurrentDay();
        expect(controller.currentSession.allowedActions.canContinueTrip, true);

        await controller.switchOwner(
          const TrackingOwner(userId: 'other', organizationId: 'org'),
        );
        expect(controller.currentSession.currentTrip, isNull);
        expect(controller.currentSession.allowedActions.canContinueTrip, false);
      });

      test('shows no Trip of the previous account after a switch', () async {
        await app.start('Private');
        await controller.endCurrentDay();
        const next = TrackingOwner(userId: 'other', organizationId: 'org');
        final leaks = <String>[];
        void look(TrackingSessionSnapshot session, String where) {
          if (controller.currentOwner.userId != next.userId) return;
          if (session.currentTrip != null ||
              session.allowedActions.canContinueTrip) {
            leaks.add(where);
          }
        }

        final sessions = controller.sessionStream
            .listen((session) => look(session, 'the stream'));
        addTearDown(sessions.cancel);
        await Future<void>.delayed(Duration.zero);

        // The app looks again at the phone while the account is switched.
        var switched = false;
        final switching =
            controller.switchOwner(next).whenComplete(() => switched = true);
        while (!switched) {
          unawaited(controller.checkReadiness());
          await Future<void>.delayed(Duration.zero);
          look(controller.currentSession, 'the current session');
        }
        await switching;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        look(controller.currentSession, 'the session at the end');
        expect(leaks, isEmpty);
      });

      test('exports only what is finished, unless asked for more', () async {
        const format = TrackExportFormat.gpx;
        const snapshot = TrackExportOptions(allowIncompleteTrackSnapshot: true);
        final files = controller.exportFiles;
        final trip = await app.start('Open');

        // While it records, and between two days for the Trip.
        for (final export in <Future<Object?> Function()>[
          () => controller.exportTrack(trackId: trip, format: format),
          () => files.prepareTrackForSharing(trackId: trip, format: format),
        ]) {
          await expectLater(
            export(),
            refused<TrackingStorageException>('export_track_incomplete'),
          );
        }
        await controller.exportTrack(
          trackId: trip,
          format: format,
          options: snapshot,
        );
        app.later();
        await controller.endCurrentDay();
        await controller.exportTrack(trackId: trip, format: format);
        for (final export in <Future<Object?> Function()>[
          () => controller.exportTrip(tripId: trip, format: format),
          () => files.prepareTripForSharing(tripId: trip, format: format),
        ]) {
          await expectLater(
            export(),
            refused<TrackingStorageException>('export_trip_incomplete'),
          );
        }
        await controller.exportTrip(
          tripId: trip,
          format: format,
          options: snapshot,
        );

        await controller.completeTrip(trip);
        await controller.exportTrip(tripId: trip, format: format);
        await expectLater(
          controller.exportTrip(
            tripId: trip,
            format: format,
            options: const TrackExportOptions(
              geometry: DerivedTrackGeometry('run'),
            ),
          ),
          refused<TrackingStorageException>(
            'trip_derived_geometry_unsupported',
          ),
        );
        await expectLater(
          controller.exportTrack(trackId: 'unknown', format: format),
          refused<TrackingOwnershipException>('owner_scope_conflict'),
        );
      });

      test('a V2 export says in its result what went wrong', () async {
        final trip = await app.start('Open');
        for (final (id, code) in <(String, String)>[
          (trip, 'export_track_incomplete'),
          ('unknown', 'track_not_found_in_owner_scope'),
        ]) {
          final operation = await controller.exports.exportTrackV2(
            TrackExportRequest(trackId: id, format: TrackExportFormat.gpx),
          );
          await expectLater(
            operation.result,
            refused<TrackingException>(code),
          );
        }
      });

      test('completes a Trip whose last day was aborted', () async {
        final trip = await app.start('Tour');
        app.later();
        await controller.endCurrentDay();
        app.later();
        await controller.continueTrip(trip);
        await controller.privacy.abortCurrentTrack(const AbortTrackRequest());
        expect(controller.currentSession.currentTrip?.id, trip);

        final done = await controller.completeTrip(trip);
        expect(done.trip.status, TripStatus.completed);
        expect(controller.currentSession.currentTrip, isNull);
        await controller.deleteTrip(trip);
        expect(await controller.getTrip(trip), isNull);
      });

      test('answers for an unknown route with the same codes', () async {
        const unknown = 'unknown';
        for (final read in <Future<Object?> Function()>[
          () => controller.summaries.routeSummary(unknown),
          () => controller.summaries.tripSummary(unknown),
          () => controller.maps.loadTrackMap(unknown),
          () => controller.maps.loadTripMap(unknown),
          () => controller.stops.listTrackStops(unknown),
          () => controller.stops.listTripStops(unknown),
          () => controller.geometry.listDerivedGeometry(unknown),
          () => controller.geometry.loadTrackGeometry(unknown),
        ]) {
          await expectLater(
            read(),
            refused<TrackingOwnershipException>('owner_scope_conflict'),
          );
        }
        for (final read in <Future<Object?> Function()>[
          () => controller.quality.trackQualitySummary(unknown),
          () => controller.managedExports.listManagedExports(unknown),
          () => controller.privacy.deleteRecordedTrack(
                const DeleteTrackRequest(trackId: unknown, confirmed: true),
              ),
          () => controller.privacy.eraseTrackEverywhere(
                const EraseTrackRequest(trackId: unknown, confirmed: true),
              ),
        ]) {
          await expectLater(
            read(),
            refused<TrackingOwnershipException>(
              'track_not_found_in_owner_scope',
            ),
          );
        }
        await expectLater(
          controller.quality.tripQualitySummary(unknown),
          refused<TrackingOwnershipException>('trip_not_found_in_owner_scope'),
        );
        await expectLater(
          controller.managedExports.deleteManagedExport(unknown),
          refused<TrackingOwnershipException>(
            'managed_export_not_found_in_owner_scope',
          ),
        );
      });

      test('summarizes and draws a recording and an ended day', () async {
        final trip = await app.start('trip');
        final live = await controller.maps.loadTrackMap(trip);
        expect(live.views.last, RouteGeometryView.raw);
        app.later();
        await controller.endCurrentDay();

        final summary = await controller.summaries.routeSummary(trip);
        expect(summary.segmentCount, 1);
        expect(summary.stopCount, 0);
        expect(summary.endedAt, isNotNull);
        expect((await controller.summaries.tripSummary(trip)).legCount, 1);

        for (final map in <RouteMap>[
          await controller.maps.loadTrackMap(trip),
          await controller.maps.loadTripMap(trip),
        ]) {
          expect(map.view, RouteGeometryView.cleaned);
          expect(map.views, <RouteGeometryView>[
            RouteGeometryView.cleaned,
            RouteGeometryView.raw,
          ]);
        }
        await expectLater(
          controller.maps.loadTrackMap(trip, isCancelled: () => true),
          refused<TrackingException>('route_map_cancelled'),
        );
      });

      test('aborts, deletes and erases by the same rules', () async {
        final privacy = controller.privacy;
        await expectLater(
          privacy.abortCurrentTrack(const AbortTrackRequest()),
          refused<TrackingConflictException>('no_abortable_track'),
        );
        final trip = await app.start('trip');
        await expectLater(
          privacy.deleteRecordedTrack(DeleteTrackRequest(trackId: trip)),
          refused<TrackingConflictException>(
            'destructive_action_not_confirmed',
          ),
        );
        await expectLater(
          privacy.deleteRecordedTrack(
            DeleteTrackRequest(trackId: trip, confirmed: true),
          ),
          refused<TrackingConflictException>('track_not_deletable'),
        );
        app.later();
        await controller.endCurrentDay();
        app.later();
        final second = (await controller.continueTrip(trip)).leg.trackId;

        // One day of several can't go alone.
        for (final remove in <Future<Object> Function()>[
          () => privacy.deleteRecordedTrack(
                DeleteTrackRequest(trackId: trip, confirmed: true),
              ),
          () => privacy.eraseTrackEverywhere(
                EraseTrackRequest(trackId: trip, confirmed: true),
              ),
        ]) {
          await expectLater(
            remove(),
            refused<TrackingStorageException>('track_is_trip_leg'),
          );
        }
        expect(await app.current(), (trip, TrackerLifecycle.tracking));

        // Aborting a day keeps the Trip and its earlier days.
        await privacy.abortCurrentTrack(const AbortTrackRequest(reason: 'why'));
        final aborted = (await controller.getTrack(second))!;
        expect(
          (aborted.status, aborted.terminalReasonCode),
          (TrackStatus.failed, 'cancelled_by_host'),
        );
        final kept = (await controller.getTrip(trip))!;
        expect((kept.status, kept.legCount), (TripStatus.suspended, 2));

        // A route is erased while it records.
        final erased = await app.start('erased');
        await privacy.eraseTrackEverywhere(
          EraseTrackRequest(trackId: erased, confirmed: true),
        );
        expect(await app.current(), (null, TrackerLifecycle.idle));
        expect(await controller.getTrip(erased), isNull);

        final single = await app.start('single');
        await privacy.abortCurrentTrack(const AbortTrackRequest());
        expect(
          (await controller.getTrip(single))!.status,
          TripStatus.failed,
        );
        await privacy.deleteRecordedTrack(
          DeleteTrackRequest(trackId: single, confirmed: true),
        );
        expect(await controller.getTrip(single), isNull);
      });

      test('deletes old routes and a whole person by the same rules', () async {
        final storage = controller.storage;
        const other = TrackingOwner(userId: 'other', organizationId: 'org');
        await controller.switchOwner(other);
        final theirs =
            (await controller.startTrip(const TripStartRequest())).trip.id;
        await controller.completeTrip(theirs);
        await controller.switchOwner(_owner);

        final old = await app.start('old');
        app.later();
        await controller.endCurrentDay();
        app.later();
        await controller.continueTrip(old);
        await controller.completeTrip(old);
        final single = await app.start('single');
        await controller.privacy.abortCurrentTrack(const AbortTrackRequest());
        final exported = await app.start('exported');
        await controller.completeTrip(exported);
        await (await controller.exports.exportTrackV2(
          TrackExportRequest(
            trackId: exported,
            format: TrackExportFormat.gpx,
          ),
        ))
            .result;
        final suspended = await app.start('suspended');
        await controller.endCurrentDay();
        app.later();
        final limit = app.now;
        app.later();
        final going = await app.start('going');

        (List<String>, Map<String, String?>, bool) told(RouteCleanup answer) =>
            (
              <String>[for (final item in answer.routes) item.trip.id],
              <String, String?>{
                for (final item in answer.kept) item.trip.id: item.keptBecause,
              },
              answer.deleted,
            );
        final expected = (
          <String>[old, single],
          <String, String?>{
            exported: RouteKeptReasons.hasExports,
            suspended: RouteKeptReasons.notEnded,
          },
        );
        final preview = told(await storage.previewRoutesBefore(limit));
        expect(preview.$1, expected.$1);
        expect(preview.$2, expected.$2);
        expect(preview.$3, isFalse);
        for (final remove in <Future<Object> Function()>[
          () => storage.deleteRoutesBefore(limit),
          storage.eraseEverything,
        ]) {
          await expectLater(
            remove(),
            refused<TrackingConflictException>(
              'destructive_action_not_confirmed',
            ),
          );
        }

        final events = <TrackHistoryChangeKind>[];
        final subscription = controller.trackHistoryEvents
            .listen((event) => events.add(event.kind));
        addTearDown(subscription.cancel);
        final answer =
            told(await storage.deleteRoutesBefore(limit, confirmed: true));
        expect(answer.$1, expected.$1);
        expect(answer.$2, expected.$2);
        expect(answer.$3, isTrue);
        expect(await controller.getTrip(old), isNull);
        expect(await app.current(), (going, TrackerLifecycle.tracking));
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(events, contains(TrackHistoryChangeKind.deleted));

        final report = await storage.eraseEverything(confirmed: true);
        expect(report.status, 'completed');
        expect(
          <String, String>{
            for (final part in report.artifacts) part.artifact: part.status,
          },
          <String, String>{
            for (final artifact in <String>[
              TrackArtifactKinds.canonicalRoute,
              TrackArtifactKinds.nativeJournal,
              TrackArtifactKinds.uploadOutbox,
              TrackArtifactKinds.managedExport,
              TrackArtifactKinds.damagedCopy,
            ])
              artifact: TrackArtifactActionStatuses.removed,
            TrackArtifactKinds.externalCopies:
                TrackArtifactActionStatuses.unmanaged,
          },
        );
        expect(await app.current(), (null, TrackerLifecycle.idle));
        expect(controller.currentSession.allowedActions.canStartNew, isTrue);
        expect(
          (await controller.listTripPage(const TripQuery(owner: _owner))).items,
          isEmpty,
        );
        await controller.switchOwner(other);
        expect(await controller.getTrip(theirs), isNotNull);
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
