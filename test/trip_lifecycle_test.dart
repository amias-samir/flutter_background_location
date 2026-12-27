import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'test_support.dart';

const _owner = TrackingOwner(
  userId: 'trip-user',
  organizationId: 'trip-organization',
);

final class _RecordingTripUploader implements TripCompletionUploader {
  final List<String> keys = <String>[];
  final List<int> revisions = <int>[];

  /// What each call does instead of returning, one after the other.
  final List<Future<void> Function()> faults = <Future<void> Function()>[];

  @override
  Future<void> uploadTripCompletion({
    required Trip trip,
    required int lifecycleRevision,
    required String idempotencyKey,
  }) async {
    if (faults.isNotEmpty) await faults.removeAt(0)();
    keys.add(idempotencyKey);
    revisions.add(lifecycleRevision);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('Start, End day, Continue, and Complete create ordered daily legs',
      () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final oldTrack = await harness.repository.createTrack(
      userId: _owner.userId,
      organizationId: _owner.organizationId,
      routeId: 'old_terminal_trip',
      config: const TrackingConfig(),
      requestedTrackId: 'old-terminal-trip',
    );
    await harness.repository.markTrackActive(oldTrack);
    await harness.repository.completeTrack(oldTrack, reason: 'old_completed');
    final adapter = FakeTrackerAdapter();
    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: adapter,
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(controller.dispose);

    final started = await controller.startTrip(
      const TripStartRequest(
        routeId: 'three_day_route',
        operationId: 'start-operation',
        routePresentation: MultiDayRoutePresentation.connectDailyLegs,
        config: TrackingConfig(captureIntent: RouteCaptureIntent.walking),
      ),
    );
    final replayedStart = await controller.startTrip(
      const TripStartRequest(
        routeId: 'ignored_on_idempotent_replay',
        operationId: 'start-operation',
      ),
    );
    expect(replayedStart.trip.id, started.trip.id);
    expect(replayedStart.leg.trackId, started.leg.trackId);

    final ended = await controller.endCurrentDay(
      reason: 'overnight',
      operationId: 'end-day-1',
    );
    expect(ended.trip.status, TripStatus.suspended);
    expect(ended.leg.trackStatus, TrackStatus.completed);
    expect(adapter.calls.where((call) => call.method == 'stop'), hasLength(1));

    final replayedEnd = await controller.endCurrentDay(
      reason: 'overnight',
      operationId: 'end-day-1',
    );
    expect(replayedEnd.trip.id, ended.trip.id);
    expect(replayedEnd.leg.trackId, ended.leg.trackId);

    harness.now = harness.now.add(const Duration(days: 1));
    final continued = await controller.continueTrip(
      started.trip.id,
      operationId: 'continue-day-2',
    );
    final replayedContinue = await controller.continueTrip(
      started.trip.id,
      operationId: 'continue-day-2',
    );
    expect(continued.disposition, TripContinueDisposition.createdLeg);
    expect(replayedContinue.leg.trackId, continued.leg.trackId);
    expect(continued.leg.trackId, isNot(started.leg.trackId));

    final completed = await controller.completeTrip(
      started.trip.id,
      operationId: 'complete-trip',
    );
    final bundle = await controller.loadTripBundle(started.trip.id);
    expect(completed.trip.status, TripStatus.completed);
    expect(bundle.legs.map((leg) => leg.legNumber), <int>[1, 2]);
    expect(
      bundle.legs.map((leg) => leg.trackStatus),
      everyElement(TrackStatus.completed),
    );
    expect(bundle.trip.routeId, started.trip.routeId);
    expect(
      bundle.trip.routePresentation,
      MultiDayRoutePresentation.connectDailyLegs,
    );
    expect(bundle.trip.captureIntent, RouteCaptureIntent.walking);

    await harness.repository.deleteTracksExceptForOwner(
      _owner,
      <String>{bundle.legs.last.trackId},
    );
    expect(await harness.repository.getTrack(oldTrack), isNull);
    for (final leg in bundle.legs) {
      expect(
        await harness.repository.getTrack(leg.trackId),
        isNotNull,
        reason: 'Retention must preserve every leg in the retained Trip.',
      );
    }

    await expectLater(
      controller.continueTrip(started.trip.id),
      throwsA(
        isA<TrackingTripException>().having(
          (error) => error.code,
          'code',
          'completed_trip_confirmation_required',
        ),
      ),
    );

    final transport = _RecordingTripUploader();
    final completionUploader = TripCompletionUploadService(
      repository: harness.repository,
      owner: _owner,
      uploader: transport,
      leaseOwner: 'test-trip-uploader',
      clock: () => harness.now,
    );
    expect(await completionUploader.tryDrain(), 1);
    expect(transport.keys, <String>[
      'trip:${started.trip.id}:completion:v${completed.trip.lifecycleRevision}',
    ]);
    expect(
      await harness.repository.hasAcknowledgedTripCompletion(
        tripId: started.trip.id,
      ),
      isTrue,
    );
    await expectLater(
      controller.continueTrip(
        started.trip.id,
        operationId: 'continue-after-upload',
        confirmCompletedTripContinuation: true,
      ),
      throwsA(
        isA<TrackingTripException>().having(
          (error) => error.code,
          'code',
          'trip_already_finalized',
        ),
      ),
    );
  });

  test(
      'the next day of a Trip an older version began keeps its choices under '
      'the current rules', () async {
    final directory = await Directory.systemTemp.createTemp('fbl-next-day-');
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/route.sqlite';
    final harness = RepositoryHarness(path: path);
    await harness.initialize();
    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: FakeTrackerAdapter(),
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(controller.dispose);

    /// Ends the first day of a new Trip, stored without [unknown], as by a
    /// version that did not have those options yet, and starts the next.
    Future<(TrackingConfig, TrackingConfig)> nextDay(
      TrackingConfig config, {
      Set<String> unknown = const <String>{},
    }) async {
      final started = await controller.startTrip(
        TripStartRequest(routeId: 'long_trip', config: config),
      );
      await controller.endCurrentDay();
      final database = await databaseFactoryFfi.openDatabase(
        path,
        options: OpenDatabaseOptions(singleInstance: false),
      );
      await retryWhileLocked(
        () => database.update(
          'tracks',
          <String, Object?>{
            'configuration_json': jsonEncode(
              config.toMap()..removeWhere((key, _) => unknown.contains(key)),
            ),
          },
          where: 'id = ?',
          whereArgs: <Object?>[started.leg.trackId],
        ),
      );
      await database.close();
      final next = await controller.continueTrip(started.trip.id);
      expect(next.disposition, TripContinueDisposition.createdLeg);
      Future<TrackingConfig> configOf(String trackId) async =>
          (await harness.repository.getTrack(trackId))!.config;
      final configs = (
        await configOf(started.leg.trackId),
        await configOf(next.leg.trackId),
      );
      await controller.completeTrip(started.trip.id);
      return configs;
    }

    final (first, second) = await nextDay(
      const TrackingConfig(
        accuracy: TrackingAccuracy.precised,
        captureIntent: RouteCaptureIntent.cycling,
        movingInterval: Duration(seconds: 7),
        androidNotificationTitle: 'My ride',
      ),
      unknown: const <String>{
        'motionPolicyVersion',
        'samplingPolicyVersion',
        'turnCaptureDegrees',
        'iosTerminationRecoveryMode',
      },
    );
    expect(first.motionPolicyVersion, 1, reason: 'a past day never changes');
    expect(first.samplingPolicyVersion, 1);
    expect(first.turnCaptureDegrees, 0);
    expect(second.accuracy, TrackingAccuracy.precised);
    expect(second.captureIntent, RouteCaptureIntent.cycling);
    expect(second.movingInterval, const Duration(seconds: 7));
    expect(second.androidNotificationTitle, 'My ride');
    expect(
      second.motionPolicyVersion,
      TrackingPolicyVersions.motionPolicy,
    );
    expect(
      second.samplingPolicyVersion,
      TrackingPolicyVersions.samplingPolicy,
    );
    expect(second.turnCaptureDegrees, 45);
    expect(
      second.iosTerminationRecoveryMode,
      IosTerminationRecoveryMode.significantChange,
    );

    // What a host chose itself stays, also when it is the old default.
    final (_, chosen) = await nextDay(
      const TrackingConfig(
        turnCaptureDegrees: 0,
        iosTerminationRecoveryMode: IosTerminationRecoveryMode.interrupted,
      ),
    );
    expect(chosen.turnCaptureDegrees, 0);
    expect(
      chosen.iosTerminationRecoveryMode,
      IosTerminationRecoveryMode.interrupted,
    );
  });

  test('completing a Trip later leaves the end of its last day', () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: FakeTrackerAdapter(),
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(controller.dispose);
    final started = await controller.startTrip(
      const TripStartRequest(routeId: 'two_days', dayLabel: 'Arrival'),
    );
    expect(started.leg.dayLabel, 'Arrival');
    final ended = await controller.endCurrentDay();
    final dayEnd = ended.leg.endedAt!;

    harness.now = harness.now.add(const Duration(days: 2));
    final completed = await controller.completeTrip(started.trip.id);

    final leg = (await controller.loadTripBundle(started.trip.id)).legs.single;
    expect(leg.endedAt, dayEnd);
    expect(leg.dayLabel, 'Arrival');
    expect(completed.trip.endedAt!.isAfter(dayEnd), isTrue);
  });

  test('a Trip completion that fails or never returns is tried again',
      () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: FakeTrackerAdapter(),
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(controller.dispose);
    final tripId = (await controller.startTrip(
      const TripStartRequest(routeId: 'one_day'),
    ))
        .trip
        .id;
    await controller.completeTrip(tripId);
    final transport = _RecordingTripUploader()
      ..faults.addAll(<Future<void> Function()>[
        () => Completer<void>().future,
        () => throw StateError('https://server.example refused user 42'),
      ]);
    final service = TripCompletionUploadService(
      repository: harness.repository,
      owner: _owner,
      uploader: transport,
      leaseDuration: const Duration(milliseconds: 50),
      retryDelay: const Duration(minutes: 1),
      clock: () => harness.now,
    );
    await service.enqueue(tripId);

    // The type says what failed. The text may name a server or an account.
    for (final error in <String>['TimeoutException', 'StateError']) {
      await expectLater(service.tryDrain(), throwsA(anything));
      final entry = (await harness.repository.listTripUploadEntriesForOwner(
        _owner,
      ))
          .single;
      expect(entry.state, TripUploadOutboxState.pending);
      expect(entry.lastError, error);
      expect(await service.tryDrain(), 0, reason: 'it waits for its turn');
      harness.now = harness.now.add(const Duration(minutes: 1));
    }
    expect(await service.tryDrain(), 1);
    expect(transport.keys, hasLength(1));
  });

  test('startup recovers a prepared Continue operation exactly once', () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final firstTrack = await harness.repository.createTrack(
      userId: _owner.userId,
      organizationId: _owner.organizationId,
      routeId: 'recovery_trip',
      config: const TrackingConfig(),
      requestedTrackId: 'recovery-trip',
    );
    await harness.repository.markTrackActive(firstTrack);
    await harness.repository.completeTrack(
      firstTrack,
      reason: 'first_day_completed',
      operationId: 'complete-first-day',
    );
    final prepared = await harness.repository.prepareNextTripLeg(
      owner: _owner,
      tripId: firstTrack,
      config: const TrackingConfig(),
      operationId: 'prepared-continue',
      confirmCompletedTripContinuation: true,
    );
    expect(prepared.created, isTrue);
    expect(prepared.track.status, TrackStatus.starting);

    final adapter = FakeTrackerAdapter();
    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: adapter,
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(() async {
      final trip = await controller.getTrip(firstTrack);
      if (trip != null && trip.status != TripStatus.completed) {
        await controller.completeTrip(
          trip.id,
          operationId: 'recovery-cleanup',
        );
      }
      await controller.dispose();
    });

    final recoveredTrack = await controller.getTrack(prepared.track.id);
    expect(recoveredTrack?.status, TrackStatus.active);
    expect(controller.currentStatus.trackId, prepared.track.id);
    expect(controller.currentStatus.lifecycle, TrackerLifecycle.tracking);
    expect(
      adapter.calls
          .where((call) => call.method == 'start')
          .map((call) => call.arguments['trackId']),
      <Object?>[prepared.track.id],
    );
    expect(await harness.repository.pendingTripOperations(), isEmpty);

    final replay = await controller.continueTrip(
      firstTrack,
      operationId: 'prepared-continue',
      confirmCompletedTripContinuation: true,
    );
    expect(replay.leg.trackId, prepared.track.id);
    expect((await controller.loadTripBundle(firstTrack)).legs, hasLength(2));
  });

  test('deleting a terminal Trip cascades every daily leg and outbox row',
      () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: FakeTrackerAdapter(),
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(controller.dispose);

    final started = await controller.startTrip(
      const TripStartRequest(operationId: 'delete-start'),
    );
    await controller.endCurrentDay(operationId: 'delete-end-day');
    final next = await controller.continueTrip(
      started.trip.id,
      operationId: 'delete-continue',
    );
    await controller.completeTrip(
      started.trip.id,
      operationId: 'delete-complete',
    );
    final trackIds = <String>[started.leg.trackId, next.leg.trackId];

    await controller.deleteTrip(started.trip.id);

    expect(await controller.getTrip(started.trip.id), isNull);
    for (final trackId in trackIds) {
      expect(await controller.getTrack(trackId), isNull);
    }
    expect(
      await harness.repository.listTripUploadEntriesForOwner(_owner),
      isEmpty,
    );
  });

  test('startup finishes a prepared End-day after stopping matching native',
      () async {
    final harness = RepositoryHarness();
    await harness.initialize();
    final trackId = await harness.repository.createTrack(
      userId: _owner.userId,
      organizationId: _owner.organizationId,
      config: const TrackingConfig(),
      requestedTrackId: 'recover-end-day',
    );
    await harness.repository.markTrackActive(trackId);
    await harness.repository.beginTripOperation(
      owner: _owner,
      tripId: trackId,
      trackId: trackId,
      type: TripOperationType.endDay,
      operationId: 'prepared-end-day',
      reason: 'overnight',
    );
    final adapter = FakeTrackerAdapter();
    await adapter.start(trackId: trackId, config: const TrackingConfig());

    final controller = await TrackingClient.openWithTrips(
      owner: _owner,
      repository: harness.repository,
      trackerAdapter: adapter,
      exportFileWriter: FakeExportFileWriter(),
      clock: () => harness.now,
    );
    addTearDown(controller.dispose);

    final trip = await controller.getTrip(trackId);
    final track = await controller.getTrack(trackId);
    expect(trip?.status, TripStatus.suspended);
    expect(track?.status, TrackStatus.completed);
    expect(await harness.repository.pendingTripOperations(), isEmpty);
    expect(await adapter.isRunning(), isFalse);
    expect(
      adapter.calls
          .where((call) => call.method == 'stop')
          .map((call) => call.arguments['trackId']),
      <Object?>[trackId],
    );
  });
}
