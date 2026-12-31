import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_support.dart';

/// When [RepositoryHarness]' clock starts.
final _start = DateTime.utc(2026, 7, 20, 8);

/// Fixes that arrive after their route was closed, and when an interruption
/// ends.
void main() {
  late RepositoryHarness harness;

  setUp(() async {
    harness = RepositoryHarness();
    await harness.initialize();
  });
  tearDown(() => harness.repository.close());

  LocationSample fix(String id, int second, {String? generation}) =>
      LocationSample(
        latitude: 27.7 + second * 0.00001,
        longitude: 85.3,
        horizontalAccuracy: 5,
        capturedAt: _start.add(Duration(seconds: second)),
        eventId: id,
        captureGenerationId: generation,
      );

  Future<void> store(String trackId, LocationSample sample) =>
      harness.repository.appendPoint(PointWriteRequest(
        trackId: trackId,
        sample: sample,
        activity: const ActivitySnapshot.unknown(),
        motionState: MotionState.moving,
        accepted: true,
        qualityFlags: 0,
      ));

  test('an interruption noticed hours later ends at the newest fix', () async {
    final trackId = await harness.createActiveTrack();
    final start = harness.now;
    await store(trackId, fix('a', 10));
    await store(trackId, fix('b', 60));
    harness.now = start.add(const Duration(hours: 5));

    await harness.repository.interruptTrack(trackId, reason: 'test');

    final bundle = await harness.repository.loadTrackBundle(trackId);
    expect(bundle.segments.single.segment.endedAt,
        start.add(const Duration(seconds: 60)));
    expect(bundle.summary!.recording, const Duration(seconds: 60));
  });

  test('an interruption before the first fix has no recording time', () async {
    final trackId = await harness.createActiveTrack();
    final start = harness.now;
    harness.now = start.add(const Duration(minutes: 3));

    await harness.repository.interruptTrack(trackId, reason: 'test');

    final bundle = await harness.repository.loadTrackBundle(trackId);
    expect(bundle.segments.single.segment.endedAt, start);
    expect(bundle.summary!.recording, Duration.zero);
  });

  for (final paused in <bool>[true, false]) {
    test(
        'late fixes of ${paused ? 'a paused' : 'an interrupted'} route get '
        'their own segment and leave the route as it was', () async {
      final trackId = await harness.createActiveTrack();
      final start = harness.now;
      await store(trackId, fix('a', 10));
      harness.now = start.add(const Duration(minutes: 1));
      if (paused) {
        await harness.repository.pauseTrack(trackId, reason: 'user_paused');
      } else {
        await harness.repository.interruptTrack(trackId, reason: 'lost');
      }
      final before = (await harness.repository.getTrack(trackId))!;
      harness.now = start.add(const Duration(hours: 1));

      final reopened = await harness.repository.reopenForLateFixes(
        trackId,
        startedAt: start.add(const Duration(minutes: 30)),
      );
      expect(reopened.status, TrackStatus.active);
      await store(trackId, fix('late-1', 1800));
      await store(trackId, fix('late-2', 1860));
      await harness.repository.closeAfterLateFixes(before);

      final after = (await harness.repository.getTrack(trackId))!;
      expect(after.status, before.status);
      expect(after.pausedAt, before.pausedAt);
      expect(after.completionReason, before.completionReason);
      expect(after.segmentCount, 2);
      final bundle = await harness.repository.loadTrackBundle(trackId);
      expect(
        bundle.segments.last.segment.startedAt,
        start.add(const Duration(minutes: 30)),
      );
      expect(
        bundle.segments.last.segment.endedAt,
        start.add(const Duration(minutes: 31)),
      );
      // The hour in between is not part of the recording.
      expect(bundle.summary!.recording, const Duration(seconds: 10 + 60));
      final trip = await harness.repository.getTripForOwner(
        const TrackingOwner(userId: 'user-1', organizationId: 'org-1'),
        trackId,
      );
      expect(trip!.status, TripStatus.suspended);
    });
  }

  test('a route reopened without any fix keeps its segments', () async {
    final trackId = await harness.createActiveTrack();
    await store(trackId, fix('a', 10));
    await harness.repository.pauseTrack(trackId, reason: 'user_paused');
    final before = (await harness.repository.getTrack(trackId))!;

    await harness.repository
        .reopenForLateFixes(trackId, startedAt: harness.now);
    await harness.repository.closeAfterLateFixes(before);

    final after = (await harness.repository.getTrack(trackId))!;
    expect(after.segmentCount, 1);
    expect(
      (await harness.repository.loadTrackBundle(trackId)).segments,
      hasLength(1),
    );
  });

  test('a completed route and a second active route are never reopened',
      () async {
    final completed = await harness.createActiveTrack(trackId: 'completed');
    await harness.repository.completeTrack(completed, reason: 'done');
    await expectLater(
      harness.repository.reopenForLateFixes(completed, startedAt: harness.now),
      throwsStateError,
    );
    final paused = await harness.createActiveTrack(trackId: 'paused');
    await harness.repository.pauseTrack(paused, reason: 'later');
    await harness.createActiveTrack(trackId: 'running');
    await expectLater(
      harness.repository.reopenForLateFixes(paused, startedAt: harness.now),
      throwsStateError,
    );
  });

  test('stored fixes count per capture generation, quarantined ones too',
      () async {
    final trackId = await harness.createActiveTrack();
    await store(trackId, fix('a', 1, generation: 'one'));
    await store(trackId, fix('b', 2, generation: 'one'));
    await store(trackId, fix('c', 3, generation: 'two'));
    // The same fix again is still one.
    await store(trackId, fix('c', 3, generation: 'two'));
    await harness.repository.quarantineNativeEvent(
      trackId: trackId,
      eventId: 'd',
      errorType: 'ArgumentError',
      failureCount: 3,
      payload: const <String, Object?>{'captureGenerationId': 'two'},
    );

    expect(
      await harness.repository.storedFixCounts(trackId),
      <String, int>{'one': 2, 'two': 2},
    );
  });
}
