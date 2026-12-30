import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite_logger.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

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

const _first = TrackingOwner(userId: 'user-1', organizationId: 'org-1');
const _second = TrackingOwner(userId: 'user-2', organizationId: 'org-1');

/// Flows after which a phone used to refuse every new route.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late RepositoryHarness harness;
  late FakeNativeDevice device;

  setUp(() async {
    harness = RepositoryHarness();
    await harness.initialize();
    device = FakeNativeDevice();
  });

  // A failed test leaves its route open, and in-memory databases are shared.
  tearDown(() => harness.repository.close());

  Future<TrackingController> open(
    LeasedFakeTracker tracker, {
    TrackingOwner owner = _first,
    TrackUploader? uploader,
  }) =>
      TrackingClient.open(
        owner: owner,
        uploader: uploader,
        trackerAdapter: tracker,
        repository: harness.repository,
        exportFileWriter: _MemoryWriter(),
        clock: () => harness.now,
      );

  Future<void> until(Future<bool> Function() condition) async {
    for (var attempt = 0; attempt < 200; attempt += 1) {
      if (await condition()) return;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('Condition was not reached before the test timeout.');
  }

  test('SYS-1 a new route starts after Stop in the notification', () async {
    final controller = await open(LeasedFakeTracker(device));
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'first'),
    );

    device.tapNotification(NativeUserActionType.stop);
    await until(
      () async =>
          (await controller.getTrack(first.trackId))!.status ==
          TrackStatus.completed,
    );
    await until(() async => device.userAction == null);

    final second = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'second'),
    );
    expect(second.track.status, TrackStatus.active);
    expect(device.trackId, second.trackId);
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('SYS-1 a new route starts after the current one is aborted', () async {
    final tracker = LeasedFakeTracker(device);
    final controller = await open(tracker);
    await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'aborted'),
    );
    await TrackingPrivacyService(
      repository: harness.repository,
      tracker: tracker,
      owner: _first,
    ).abortCurrentTrack(const AbortTrackRequest());
    expect(device.hasLease, isFalse);

    final second = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'second'),
    );
    expect(second.track.status, TrackStatus.active);
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('SYS-1 a late phone status never reopens an aborted route', () async {
    final tracker = LeasedFakeTracker(device);
    final controller = await open(tracker);
    final aborted = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'aborted'),
    );
    await TrackingPrivacyService(
      repository: harness.repository,
      tracker: tracker,
      owner: _first,
    ).abortCurrentTrack(const AbortTrackRequest());
    tracker.emitLateStatus(TrackerLifecycle.idle, aborted.trackId);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await harness.repository.interruptTrack(aborted.trackId, reason: 'late');

    expect(
      (await controller.getTrack(aborted.trackId))!.status,
      TrackStatus.failed,
    );
    await controller.dispose();
  });

  test('SYS-2 the next user starts a route after an account switch', () async {
    final controller = await open(LeasedFakeTracker(device));
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'first user'),
    );
    await controller.switchOwner(
      _second,
      policy: OwnerSwitchPolicy.pauseAndPreserveCurrent,
    );

    final second = await controller.startNewTrack(
      const TrackStartRequest(owner: _second, routeId: 'second user'),
    );
    expect(second.track.status, TrackStatus.active);
    expect(device.trackId, second.trackId);
    await controller.completeCurrentTrack();

    // The first user's route is still there and resumes.
    await controller.switchOwner(_first);
    final resumed = await controller.resumeCurrentTrack();
    expect(resumed.trackId, first.trackId);
    expect(device.trackId, first.trackId);
    expect(device.capturing, isTrue);
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('SYS-2 the next user starts after the app was reopened', () async {
    final controller = await open(LeasedFakeTracker(device));
    await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'first user'),
    );
    await controller.pauseCurrentTrack();
    device.killProcess();

    final reopened = await open(LeasedFakeTracker(device), owner: _second);
    final second = await reopened.startNewTrack(
      const TrackStartRequest(owner: _second, routeId: 'second user'),
    );
    expect(second.track.status, TrackStatus.active);
    await reopened.completeCurrentTrack();
    await reopened.dispose();
  });

  test('AND-1 a failed native session never blocks the next route', () async {
    final controller = await open(LeasedFakeTracker(device));
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'revoked'),
    );
    await controller.completeCurrentTrack();
    // What a phone kept when stopping without location permission failed.
    device
      ..trackId = first.trackId
      ..state = 'failed';

    final second = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'next'),
    );
    expect(second.track.status, TrackStatus.active);
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('AND-1 a completed route the phone still calls interrupted is released',
      () async {
    final controller = await open(LeasedFakeTracker(device));
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'leftover'),
    );
    await controller.completeCurrentTrack();
    device
      ..trackId = first.trackId
      ..state = 'interrupted';

    final second = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'next'),
    );
    expect(second.track.status, TrackStatus.active);
    expect(device.trackId, second.trackId);
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('SYS-3 a route the phone resumed by itself is adopted', () async {
    final controller = await open(LeasedFakeTracker(device));
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'restarted'),
    );
    // The app opened before the phone restarted capture, so Dart closed the
    // route; the phone then came back and kept recording it.
    device.killProcess();
    final interrupted = await open(LeasedFakeTracker(device));
    expect(
      (await interrupted.getTrack(first.trackId))!.status,
      TrackStatus.interrupted,
    );
    device
      ..killProcess()
      ..capturing = true
      ..state = 'tracking'
      ..journal.add(_fix(first.trackId, 'kept', harness.now));

    final reopened = await open(LeasedFakeTracker(device));
    final adopted = (await reopened.getTrack(first.trackId))!;
    expect(adopted.status, TrackStatus.active);
    expect(device.capturing, isTrue);
    expect(adopted.acceptedPointCount, 1);
    expect(device.journal, isEmpty);
    await reopened.completeCurrentTrack();
    await reopened.dispose();
  });

  test("SYS-3 another user's restarted route is stopped and kept", () async {
    final controller = await open(LeasedFakeTracker(device));
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'restarted'),
    );
    device.killProcess();
    await open(LeasedFakeTracker(device));
    device
      ..killProcess()
      ..capturing = true
      ..state = 'tracking';

    final other = await open(LeasedFakeTracker(device), owner: _second);
    expect(device.capturing, isFalse);
    expect(
      (await harness.repository.getTrack(first.trackId))!.status,
      TrackStatus.interrupted,
    );
    final second = await other.startNewTrack(
      const TrackStartRequest(owner: _second, routeId: 'second user'),
    );
    expect(second.track.status, TrackStatus.active);
    await other.completeCurrentTrack();
    await other.dispose();
  });

  group('SYS-4 an outdated notification action never blocks opening', () {
    PendingNativeUserAction action(String trackId, NativeUserActionType type) =>
        PendingNativeUserAction(
          actionId: 'outdated',
          trackId: trackId,
          action: type,
          timestamp: harness.now,
          reason: 'notification',
        );

    for (final type in NativeUserActionType.values) {
      test('${type.name} for a deleted route', () async {
        device.userAction = action('deleted', type);
        final controller = await open(LeasedFakeTracker(device));
        expect(device.userAction, isNull);
        final started = await controller.startNewTrack(
          const TrackStartRequest(owner: _first, routeId: 'next'),
        );
        expect(started.track.status, TrackStatus.active);
        await controller.completeCurrentTrack();
        await controller.dispose();
      });

      test('${type.name} for an aborted route', () async {
        final tracker = LeasedFakeTracker(device);
        final controller = await open(tracker);
        final aborted = await controller.startNewTrack(
          const TrackStartRequest(owner: _first, routeId: 'aborted'),
        );
        await TrackingPrivacyService(
          repository: harness.repository,
          tracker: tracker,
          owner: _first,
        ).abortCurrentTrack(const AbortTrackRequest());
        device
          ..killProcess()
          ..userAction = action(aborted.trackId, type);

        final reopened = await open(LeasedFakeTracker(device));
        expect(device.userAction, isNull);
        expect(
          (await reopened.getTrack(aborted.trackId))!.status,
          TrackStatus.failed,
        );
        await reopened.dispose();
      });
    }

    test('pause for a route that was interrupted meanwhile', () async {
      final controller = await open(LeasedFakeTracker(device));
      final first = await controller.startNewTrack(
        const TrackStartRequest(owner: _first, routeId: 'interrupted'),
      );
      device
        ..killProcess()
        ..userAction = action(first.trackId, NativeUserActionType.pause);
      await harness.repository.interruptTrack(first.trackId, reason: 'test');

      final reopened = await open(LeasedFakeTracker(device));
      expect(device.userAction, isNull);
      expect(
        (await reopened.getTrack(first.trackId))!.status,
        TrackStatus.interrupted,
      );
      final resumed = await reopened.resumeCurrentTrack();
      expect(resumed.track.status, TrackStatus.active);
      await reopened.completeCurrentTrack();
      await reopened.dispose();
    });
  });

  // A backup brings the native session to a new phone, but not the routes.
  for (final state in <String>['tracking', 'paused', 'interrupted']) {
    test('a $state session restored without its route blocks nothing',
        () async {
      device
        ..trackId = 'route of the old phone'
        ..state = state
        ..sessionControlToken = 'token of the old phone';
      final controller = await open(LeasedFakeTracker(device));
      expect(controller.currentSession.allowedActions.canStartNew, isTrue);

      final started = await controller.startNewTrack(
        const TrackStartRequest(owner: _first, routeId: 'new phone'),
      );
      expect(started.track.status, TrackStatus.active);
      expect(device.trackId, started.trackId);
      await controller.completeCurrentTrack();
      await controller.dispose();
    });
  }

  test('SYS-7 leftover fixes never enter the next route', () async {
    final controller = await open(LeasedFakeTracker(device));
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'first user'),
    );
    await controller.switchOwner(
      _second,
      policy: OwnerSwitchPolicy.pauseAndPreserveCurrent,
    );
    device.journal
      ..add(_fix(first.trackId, 'leftover', harness.now))
      ..add(_fix('erased-route', 'erased', harness.now));
    device.killProcess();

    final reopened = await open(LeasedFakeTracker(device), owner: _second);
    final second = await reopened.startNewTrack(
      const TrackStartRequest(owner: _second, routeId: 'second user'),
    );
    await reopened.pauseCurrentTrack();
    expect(device.journal, isEmpty);
    final stored = (await reopened.getTrack(second.trackId))!;
    expect(stored.acceptedPointCount + stored.rejectedPointCount, 0);
    // The leftover fix is in the route it belongs to, which stays paused;
    // nothing of the erased route is kept.
    final before = await harness.repository.loadTrackBundle(first.trackId);
    expect(before.track.status, TrackStatus.paused);
    expect(
      before.segments.expand((segment) => segment.points).map(
            (point) => point.nativeEventId,
          ),
      <String>['leftover'],
    );
    await reopened.completeCurrentTrack();
    await reopened.dispose();
  });

  test('SYS-8 a storage error after a stored batch never stops recording',
      () async {
    // Fails the first read of the route after a batch committed: the fixes
    // are stored, and only the upload that follows them breaks.
    var batching = false;
    var failNextRead = false;
    var failed = false;
    await harness.repository.close();
    harness = RepositoryHarness(
      // Test-only statement hook; the API is marked experimental.
      // ignore: experimental_member_use
      databaseFactory: SqfliteDatabaseFactoryLogger(
        databaseFactoryFfi,
        options: SqfliteLoggerOptions(
          type: SqfliteDatabaseFactoryLoggerType.all,
          log: (event) {
            if (event is! SqfliteLoggerSqlEvent || failed) return;
            final sql = event.sql;
            if (batching && sql.startsWith('COMMIT')) {
              failNextRead = true;
            } else if (failNextRead &&
                sql.startsWith('SELECT * FROM tracks WHERE id = ?')) {
              failed = true;
              throw StateError('injected storage error');
            }
          },
        ),
      ),
    );
    await harness.initialize();
    final tracker = LeasedFakeTracker(device);
    final controller = await open(tracker, uploader: _RecordingUploader());
    final started = await controller.startNewTrack(
      TrackStartRequest(
        owner: _first,
        routeId: 'storage error',
        config: TrackingConfig(batchPointCount: 5),
      ),
    );
    LocationSample walking(int index) => _fix(
          started.trackId,
          'fix-$index',
          harness.now.add(Duration(seconds: 5 * index)),
          latitude: 27.7 + index * 0.0001,
        );
    tracker.deliver(walking(0));
    await until(() async => device.journal.isEmpty);
    batching = true;
    for (var index = 1; index <= 10; index += 1) {
      tracker.deliver(walking(index));
    }
    await until(() async => failed);

    batching = false;
    tracker.deliver(walking(11));
    await until(() async => device.journal.isEmpty);
    await controller.completeCurrentTrack();
    final track = (await controller.getTrack(started.trackId))!;
    expect(track.status, TrackStatus.completed);
    expect(track.acceptedPointCount + track.rejectedPointCount, 12);
    await controller.dispose();
  });

  test('SYS-9 a failed Pause never blocks Complete', () async {
    final tracker = LeasedFakeTracker(device);
    final controller = await open(tracker);
    final track = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'pause fails'),
    );
    tracker.failures['pause'] = const TrackingNativeException(
      code: 'native_state_error',
      message: 'injected',
    );
    await expectLater(
      controller.pauseCurrentTrack(),
      throwsA(isA<TrackingNativeException>()),
    );

    await controller.completeCurrentTrack();
    expect(
      (await controller.getTrack(track.trackId))!.status,
      TrackStatus.completed,
    );
    expect(await harness.repository.findPendingLifecycleCommand(), isNull);
    await controller.dispose();
  });

  test('SYS-11 dispose while recording leaves the controller usable', () async {
    final controller = await open(LeasedFakeTracker(device));
    await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'still recording'),
    );
    await expectLater(
      controller.dispose(),
      throwsA(
        isA<TrackingNativeException>()
            .having((e) => e.code, 'code', 'invalid_state'),
      ),
    );

    final paused = expectLater(
      controller.sessionStream.map((session) => session.status.lifecycle),
      emitsThrough(TrackerLifecycle.paused),
    );
    await controller.pauseCurrentTrack();
    await paused;
    await controller.completeCurrentTrack();
    await controller.dispose();
    await controller.dispose();
  });

  test('DX-7 uploads follow the user after an account switch', () async {
    final uploader = _RecordingUploader();
    final controller =
        await open(LeasedFakeTracker(device), uploader: uploader);
    final first = await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'first user'),
    );
    await controller.completeCurrentTrack();
    await until(() async => uploader.completed.contains(first.trackId));

    await controller.switchOwner(_second);
    final second = await controller.startNewTrack(
      const TrackStartRequest(owner: _second, routeId: 'second user'),
    );
    await controller.completeCurrentTrack();
    await until(() async => uploader.completed.contains(second.trackId));
    await controller.dispose();
  });

  test('SYS-6 a repaired native journal is reported and blocks nothing',
      () async {
    final controller = await open(LeasedFakeTracker(device));
    final diagnostics = controller as TrackingDiagnosticsController;
    Future<Iterable<TrackingHealthIssue>> repaired() async =>
        (await diagnostics.createSupportReport())
            .health
            .issues
            .where((issue) => issue.code == 'native_journal_repaired');
    expect(await repaired(), isEmpty);

    device.damagedJournalSetAsideAt = harness.now;
    expect((await repaired()).single.blocking, isFalse);
    await controller.startNewTrack(
      const TrackStartRequest(owner: _first, routeId: 'after the repair'),
    );
    await controller.completeCurrentTrack();
    await controller.dispose();
  });

  test('a support report says what recording cost, and nothing else', () async {
    final controller = await open(LeasedFakeTracker(device));
    await controller.startNewTrack(const TrackStartRequest(owner: _first));
    await controller.completeCurrentTrack();
    final today =
        harness.now.millisecondsSinceEpoch ~/ Duration.millisecondsPerDay;
    device.recordingDays
      ..clear()
      ..addAll(<Object?>[
        // Nobody of this account recorded that day.
        <Object?, Object?>{'epochDay': today - 3, 'recordingMs': 5},
        <Object?, Object?>{
          'epochDay': today,
          'recordingMs': 3600000,
          'lateDeliveries': 1,
          'lowPowerMs': 600000,
          'asleepAtStopMs': 1200000,
          'readings': 700,
          'batchesGivenUp': 1,
          'noticesDue': 1,
          'lateRenewals': 4,
          'place': 'elsewhere',
        },
        'damaged',
      ]);
    final report = await (controller as TrackingDiagnosticsController)
        .createSupportReport();
    final days = <Map<String, int>>[
      {
        'epochDay': today,
        'recordingMs': 3600000,
        'lateDeliveries': 1,
        'lowPowerMs': 600000,
        'asleepAtStopMs': 1200000,
        'readings': 700,
        'batchesGivenUp': 1,
        'noticesDue': 1,
        'lateRenewals': 4,
      },
    ];
    expect(report.recordingDays, days);
    expect(report.toRedactedMap()['recordingDays'], days);
    expect(report.device, isNot(contains('recordingDays')));
    await controller.dispose();
  });
}

LocationSample _fix(
  String trackId,
  String eventId,
  DateTime capturedAt, {
  double latitude = 27.7,
}) =>
    LocationSample(
      latitude: latitude,
      longitude: 85.3,
      horizontalAccuracy: 5,
      capturedAt: capturedAt,
      nativeReceivedAt: capturedAt,
      eventId: eventId,
      trackId: trackId,
    );

final class _RecordingUploader implements TrackUploader {
  final List<String> completed = <String>[];

  @override
  Future<TrackUploadAcknowledgement> uploadPoints(
    TrackUploadBatch batch,
  ) async =>
      TrackUploadAcknowledgement(acceptedThroughSequence: batch.lastSequence);

  @override
  Future<void> completeTrack(Track track) async => completed.add(track.id);
}
