import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/continuity_gap_detector.dart';
import 'package:flutter_background_location_tracker/src/application/route_decision_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// The first fix after location was off, not permitted or stopped by the
// battery saver says so. Switched off or not permitted, the phone starts a
// new capture generation afterwards; the battery saver leaves it running.
// Generated coordinates only.

const _blocked = 'location_services_disabled';
const _batterySaver = 'battery_saver_stops_location';

LocationSample _fix(
  int second, {
  double east = 0,
  double accuracy = 5,
  double? speed = 10,
  String generation = 'generation-1',
  String? blockedBy,
  bool still = false,
  bool saysStill = false,
}) {
  final at = simulatedStart.add(Duration(seconds: second));
  return LocationSample(
    latitude: simulatedLatitude,
    longitude: longitudeOf(east),
    capturedAt: at,
    horizontalAccuracy: accuracy,
    verticalAccuracy: 3,
    speed: still ? 0.1 : speed,
    speedAccuracy: saysStill ? null : 0.3,
    provider: 'fused',
    trackId: 'track',
    capturedActivity: ActivitySnapshot(
      type: still || saysStill
          ? TrackingActivityType.stationary
          : TrackingActivityType.inVehicle,
      confidence: 95,
      recordedAt: at,
      source: 'android_activity_recognition',
    ),
    nativeReceivedAt: at,
    captureGenerationId: generation,
    monotonicDomainId: 'boot',
    nativeLifecycle: TrackerLifecycle.tracking,
    samplingProfile: SamplingProfile.moving,
    mockDetectionAvailable: true,
    captureBlockedBy: blockedBy,
  );
}

TrackingContinuityDecision? _lastGap(RouteRecorder route) =>
    route.gaps[route.accepted.last.id];

void main() {
  group('LocationSample.captureBlockedBy', () {
    LocationSample parse(Map<Object?, Object?> extra) =>
        LocationSample.fromMap(<Object?, Object?>{
          'latitude': 0.5,
          'longitude': 0.5,
          'timestamp': simulatedStart.millisecondsSinceEpoch,
          ...extra,
        });

    test('is read from the payload', () {
      expect(parse({'captureBlockedBy': _blocked}).captureBlockedBy, _blocked);
    });

    test('is null when absent or malformed', () {
      expect(parse(const {}).captureBlockedBy, isNull);
      for (final value in const <Object?>[
        null,
        '',
        '  ',
        7,
        true,
        <String>[_blocked],
        <String, Object?>{'code': _blocked},
      ]) {
        expect(parse({'captureBlockedBy': value}).captureBlockedBy, isNull,
            reason: '$value');
      }
    });

    test('is kept when a fix gets the activity it will be stored with', () {
      final sample = RouteDecisionInputs.withActivity(
        _fix(0, blockedBy: _blocked),
        const ActivitySnapshot.unknown(),
        freshness: const TrackingConfig().activityFreshnessThreshold,
      );
      expect(sample.captureBlockedBy, _blocked);
    });
  });

  group('the gap the fix ends', () {
    RouteRecorder riding() {
      final route = RouteRecorder(startedAt: simulatedStart);
      for (var second = 0; second <= 60; second += 5) {
        route.add(_fix(second, east: second * 10));
      }
      return route;
    }

    test('is a permission or service loss, split and not measured', () {
      final route = riding();
      final before = route.distanceMeters;
      route.add(_fix(300,
          east: 3000, generation: 'generation-2', blockedBy: _blocked));
      expect(route.points.last.accepted, isTrue);
      final gap = _lastGap(route)!;
      expect(gap.cause, TrackingGapCause.permissionOrServiceLoss);
      expect(gap.treatment, TrackingGapTreatment.startNewSegment);
      expect(gap.excludeConnectorFromMeasuredDistance, isTrue);
      expect(route.distanceMeters, before);
      expect(route.segmentNumber, 2);
      expect(route.visibleGaps, 1);
    });

    test('is the same for any other new capture but for the cause', () {
      final route = riding();
      route.add(_fix(300, east: 3000, generation: 'generation-2'));
      final gap = _lastGap(route)!;
      expect(gap.cause, TrackingGapCause.nativeInterruption);
      expect(gap.treatment, TrackingGapTreatment.startNewSegment);
    });

    test('is one however short when the capture ended', () {
      final route = riding();
      route.add(
          _fix(65, east: 650, generation: 'generation-2', blockedBy: _blocked));
      final gap = _lastGap(route)!;
      expect(gap.cause, TrackingGapCause.permissionOrServiceLoss);
      expect(gap.treatment, TrackingGapTreatment.startNewSegment);
      // It concerns that fix alone.
      route.add(_fix(70, east: 700, generation: 'generation-2'));
      expect(_lastGap(route), isNull);
    });

    test('is none while fixes still arrive under the battery saver', () {
      final route = riding();
      final whole = RouteRecorder(startedAt: simulatedStart);
      for (var second = 0; second <= 120; second += 5) {
        whole.add(_fix(second, east: second * 10));
        if (second > 60) {
          route.add(
            _fix(second, east: second * 10, blockedBy: _batterySaver),
          );
        }
      }
      expect(route.splits, isEmpty);
      expect(route.visibleGaps, 0);
      expect(route.distanceMeters, whole.distanceMeters);
    });

    test('is one after a minute of silence under the battery saver', () {
      final route = riding();
      final before = route.distanceMeters;
      route.add(_fix(120, east: 1200, blockedBy: _batterySaver));
      expect(_lastGap(route)!.cause, TrackingGapCause.permissionOrServiceLoss);
      expect(route.segmentNumber, 2);
      expect(route.visibleGaps, 1);
      expect(route.distanceMeters, before);
    });

    test('is the same after a restart behind a rejected fix', () {
      for (final restarted in <bool>[false, true]) {
        final route = riding();
        route.add(
          _fix(300, east: 3000, accuracy: 80, blockedBy: _batterySaver),
        );
        if (restarted) route.restart();
        route.add(_fix(305, east: 3050));
        expect(route.points.last.accepted, isTrue);
        expect(
          _lastGap(route)!.cause,
          TrackingGapCause.permissionOrServiceLoss,
          reason: 'restarted: $restarted',
        );
      }
    });

    test('is one when the first fix after it is too poor to keep', () {
      final route = riding();
      route
        ..add(_fix(300,
            east: 3000,
            accuracy: 80,
            generation: 'generation-2',
            blockedBy: _blocked))
        ..add(_fix(305, east: 3050, accuracy: 80, generation: 'generation-2'))
        ..add(_fix(310, east: 3100, generation: 'generation-2'));
      expect(route.points.last.accepted, isTrue);
      expect(_lastGap(route)!.cause, TrackingGapCause.permissionOrServiceLoss);
      expect(route.segmentNumber, 2);
      route.add(_fix(315, east: 3150, generation: 'generation-2'));
      expect(_lastGap(route), isNull, reason: 'the next fix ends no gap');
    });
  });

  group('at a stop', () {
    RouteRecorder stopped() {
      final route = RouteRecorder(startedAt: simulatedStart);
      for (var second = 0; second <= 600; second += 20) {
        route.add(_fix(second, still: true));
      }
      return route;
    }

    test('the stay explains the gap when the phone was still there after it',
        () {
      final route = stopped();
      route.add(_fix(1200,
          still: true, generation: 'generation-2', blockedBy: _blocked));
      for (var second = 1220; second <= 1300; second += 20) {
        route.add(_fix(second, still: true, generation: 'generation-2'));
      }
      expect(route.accepted, hasLength(1));
      for (var second = 1305; second <= 1330; second += 5) {
        route.add(_fix(second,
            east: (second - 1300) * 10, generation: 'generation-2'));
      }
      expect(route.splits, isEmpty);
      expect(route.stops, hasLength(1));
      expect(route.visibleGaps, 0);
      expect(
        route.gaps.values.map((gap) => gap.cause).toSet(),
        <TrackingGapCause>{TrackingGapCause.expectedStationarySuppression},
      );
    });

    test('a stay no fix of the new capture was at does not hide the restart',
        () {
      // Android 7 on the way: it says still and no accuracy of its speeds, so
      // the first fixes after the restart are held back, all of them far from
      // the last route point.
      final route = RouteRecorder(startedAt: simulatedStart);
      for (var second = 0; second <= 15; second += 5) {
        route.add(
            _fix(second, east: second * 12, accuracy: 20, saysStill: true));
      }
      final before = route.distanceMeters;
      for (var second = 30; second <= 130; second += 5) {
        route.add(_fix(second,
            east: second * 12,
            accuracy: 20,
            saysStill: true,
            generation: 'generation-2',
            blockedBy: second == 30 ? _blocked : null));
      }
      expect(route.points[4].accepted, isFalse);
      expect(route.splits, <TrackingGapCause>[
        TrackingGapCause.permissionOrServiceLoss,
      ]);
      expect(
          route.gaps.values.first.excludeConnectorFromMeasuredDistance, isTrue);
      expect(before, closeTo(180, 1));
    });

    test('a departure with the first fix after it splits as for any restart',
        () {
      final route = stopped();
      route.add(_fix(1200,
          east: 90, generation: 'generation-2', blockedBy: _blocked));
      expect(route.points.last.accepted, isTrue);
      expect(route.splits, <TrackingGapCause>[
        TrackingGapCause.permissionOrServiceLoss,
      ]);
    });
  });

  test('a pause the user made stays a pause', () {
    final previous = RouteRecorder(startedAt: simulatedStart)
      ..add(_fix(0))
      ..beginSegment(simulatedStart.add(const Duration(seconds: 100)));
    previous.add(_fix(120, east: 40, blockedBy: _blocked));
    expect(_lastGap(previous)!.cause, TrackingGapCause.explicitPause);
  });

  test('the detector takes the value a rejected fix brought', () {
    final before =
        (RouteRecorder(startedAt: simulatedStart)..add(_fix(0))).points.single;
    TrackingContinuityDecision? detect(String? blockedBy) =>
        ContinuityGapDetector.detect(
          config: const TrackingConfig(),
          trackId: 'track',
          sample: _fix(70, east: 100),
          quality: FixQualityDecision(
            acceptedForGeometry: true,
            acceptedForMotionEvidence: true,
            issues: const <String>[],
            policyVersion: 5,
            qualityFlags: TrackPointQualityFlag.none,
          ),
          previousAccepted: before,
          previousRaw: before,
          currentSegmentId: before.segmentId,
          continuityPolicyVersion: 4,
          policyEpoch: null,
          fallbackLifecycle: TrackerLifecycle.tracking,
          fallbackSamplingProfile: SamplingProfile.moving,
          stayExplainsGap: false,
          captureBlockedBy: blockedBy,
        );
    expect(detect(null)!.treatment, TrackingGapTreatment.retainCurrentSegment);
    expect(detect('precise_location_required')!.cause,
        TrackingGapCause.permissionOrServiceLoss);
  });
}
