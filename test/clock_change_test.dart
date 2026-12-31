import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'stop_replay_support.dart';

// ACC-5, IOS-8: setting the phone's clock back must not cost the route the
// time until the clock catches up again.

final _t0 = DateTime.utc(2026, 11, 20, 4);
const _back = Duration(minutes: 30);

void main() {
  var events = 0;

  /// A fix [second] seconds into the route on a steady clock; [shift] is how
  /// far the phone's own clock is behind by then.
  LocationSample fix(
    String trackId,
    int second, {
    required double east,
    double speed = 1.3,
    TrackingActivityType activity = TrackingActivityType.walking,
    Duration shift = Duration.zero,
    Duration late = Duration.zero,
  }) {
    final at = _t0.add(Duration(seconds: second)).subtract(shift);
    return LocationSample(
      latitude: syntheticOrigin.latitude,
      longitude: syntheticOrigin.longitude +
          east /
              (syntheticMetersPerDegree *
                  math.cos(syntheticOrigin.latitude * math.pi / 180)),
      capturedAt: at,
      horizontalAccuracy: 5,
      verticalAccuracy: 3,
      speed: speed,
      speedAccuracy: 0.3,
      provider: 'fused',
      eventId: 'clock-${events++}',
      trackId: trackId,
      capturedActivity: ActivitySnapshot(
        type: activity,
        confidence: 90,
        recordedAt: at.subtract(const Duration(seconds: 1)),
        source: 'android_activity_recognition',
      ),
      nativeReceivedAt: at.add(late + const Duration(milliseconds: 200)),
      providerTimeDeltaMsAtReceipt: late.inMilliseconds + 200,
      captureGenerationId: 'synthetic-generation',
      nativeLifecycle: TrackerLifecycle.tracking,
      mockDetectionAvailable: true,
    );
  }

  Future<List<TrackPoint>> record(
      StopReplay run, List<LocationSample> samples) async {
    samples.forEach(run.adapter.emitLocation);
    for (var wait = 0; wait < 500; wait += 1) {
      final track = (await run.harness.repository.getTrack(run.trackId))!;
      if (track.acceptedPointCount + track.rejectedPointCount ==
          samples.length) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final bundle = await run.harness.repository.loadTrackBundle(run.trackId);
    return <TrackPoint>[
      for (final segment in bundle.segments) ...segment.points,
    ]..sort((a, b) => a.sequence.compareTo(b.sequence));
  }

  test('a walk goes on when the clock is set back', () async {
    final run = await StopReplay.start(_t0, config: const TrackingConfig());
    final points = await record(run, <LocationSample>[
      for (var i = 0; i < 40; i += 1)
        fix(run.trackId, i * 5,
            east: i * 6.5, shift: i < 20 ? Duration.zero : _back),
    ]);
    expect(points, hasLength(40));
    expect(points.where((point) => !point.accepted), isEmpty);

    // A segment of its own, so no time runs backwards inside one.
    final bundle = await run.harness.repository.loadTrackBundle(run.trackId);
    expect(bundle.segments, hasLength(2));
    for (final source in bundle.segments) {
      final segment = source.segment;
      expect(segment.endedAt?.isBefore(segment.startedAt) ?? false, isFalse);
    }
    final track = (await run.harness.repository.getTrack(run.trackId))!;
    expect(track.totalDistanceMeters, closeTo(38 * 6.5, 1));
    final summary = (await run.harness.repository.routeSummary(run.trackId))!;
    expect(summary.stopCount, 0);
    expect(summary.recording.isNegative, isFalse);
    expect(summary.moving.isNegative, isFalse);
  });

  test('a stop open at the change keeps its length, and the walk goes on',
      () async {
    final run = await StopReplay.start(_t0, config: const TrackingConfig());
    final points = await record(run, <LocationSample>[
      for (var i = 0; i < 10; i += 1) fix(run.trackId, i * 5, east: i * 6.5),
      // Eight minutes at one place, the clock set back after seven.
      for (var i = 0; i < 48; i += 1)
        fix(run.trackId, 50 + i * 10,
            east: 58 + (i.isEven ? 2 : -2),
            speed: 0.1,
            activity: TrackingActivityType.stationary,
            shift: i < 42 ? Duration.zero : _back),
      for (var i = 0; i < 20; i += 1)
        fix(run.trackId, 530 + i * 5, east: 60 + i * 6.5, shift: _back),
    ]);
    final stops = await run.harness.repository.listTrackStops(run.trackId);
    expect(stops.first.startedAt.isBefore(stops.first.endedAt!), isTrue);
    expect(
      stops.first.endedAt!.difference(stops.first.startedAt).inSeconds,
      inInclusiveRange(380, 430),
    );
    expect(points.skip(62).where((point) => !point.accepted), isEmpty);
  });

  test('an older fix delivered late is still not part of the route', () async {
    final run = await StopReplay.start(_t0, config: const TrackingConfig());
    final points = await record(run, <LocationSample>[
      for (var i = 0; i < 10; i += 1) fix(run.trackId, i * 5, east: i * 6.5),
      fix(run.trackId, 32, east: 40, late: const Duration(seconds: 20)),
      fix(run.trackId, 55, east: 70),
    ]);
    expect(points[10].accepted, isFalse);
    expect(points[10].rejectionReason, 'stale_timestamp');
    expect(points[11].accepted, isTrue);
    final bundle = await run.harness.repository.loadTrackBundle(run.trackId);
    expect(bundle.segments, hasLength(1));
  });
}
