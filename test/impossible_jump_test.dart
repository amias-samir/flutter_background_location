import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'stop_replay_support.dart';

// A jammed or simulated position can put the phone hundreds of kilometres
// away. The positions after the jump may be the real ones, so they are kept,
// but nobody travelled the line between the two places.

final _t0 = DateTime.utc(2026, 12, 25, 4);

void main() {
  var events = 0;

  LocationSample fix(
    String trackId,
    int second, {
    required double east,
    double speed = 1.3,
  }) {
    final at = _t0.add(Duration(seconds: second));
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
      eventId: 'jump-${events++}',
      trackId: trackId,
      capturedActivity: ActivitySnapshot(
        type: TrackingActivityType.walking,
        confidence: 90,
        recordedAt: at.subtract(const Duration(seconds: 1)),
        source: 'android_activity_recognition',
      ),
      nativeReceivedAt: at.add(const Duration(milliseconds: 200)),
      providerTimeDeltaMsAtReceipt: 200,
      captureGenerationId: 'synthetic-generation',
      nativeLifecycle: TrackerLifecycle.tracking,
      mockDetectionAvailable: true,
    );
  }

  Future<TrackBundle> record(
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
    return run.harness.repository.loadTrackBundle(run.trackId);
  }

  test('a jump nothing can travel is not counted, there or back', () async {
    final run = await StopReplay.start(_t0, config: const TrackingConfig());
    const away = 300000.0;
    final bundle = await record(run, <LocationSample>[
      for (var i = 0; i < 20; i += 1) fix(run.trackId, i * 5, east: i * 6.5),
      for (var i = 20; i < 40; i += 1)
        fix(run.trackId, i * 5, east: away + i * 6.5),
      for (var i = 40; i < 60; i += 1) fix(run.trackId, i * 5, east: i * 6.5),
    ]);
    expect(bundle.segments, hasLength(3));
    final track = (await run.harness.repository.getTrack(run.trackId))!;
    // Each jump costs one held fix and the line across it.
    expect(track.rejectedPointCount, 2);
    expect(track.totalDistanceMeters, closeTo((19 + 18 + 18) * 6.5, 2));
    final summary = (await run.harness.repository.routeSummary(run.trackId))!;
    expect(summary.stopCount, 0);
    expect(
      summary.distanceMeters,
      closeTo(track.totalDistanceMeters, 0.01),
    );
  });

  test('a far place that can be reached stays part of the route', () async {
    final run = await StopReplay.start(_t0, config: const TrackingConfig());
    final bundle = await record(run, <LocationSample>[
      for (var i = 0; i < 20; i += 1) fix(run.trackId, i * 5, east: i * 6.5),
      // Ten minutes without a position, 12 km further on: a train ride.
      for (var i = 0; i < 20; i += 1)
        fix(run.trackId, 700 + i * 5, east: 12000 + i * 6.5),
    ]);
    expect(bundle.segments, hasLength(1));
    final track = (await run.harness.repository.getTrack(run.trackId))!;
    expect(track.totalDistanceMeters, greaterThan(12000));
  });
}
