import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/domain/doppler_distance.dart';
import 'package:flutter_background_location_tracker/src/domain/kinematic_policy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

TrackPoint _point(
  int second, {
  required double east,
  double? speed,
  double? speedAccuracy = 0.4,
  String? rejected,
  String segment = 'segment',
}) =>
    TrackPoint(
      id: 'point-$segment-$second',
      trackId: 'track',
      segmentId: segment,
      sequence: second + 1,
      latitude: simulatedLatitude,
      longitude: longitudeOf(east),
      horizontalAccuracy: 5,
      speed: speed,
      speedAccuracy: speedAccuracy,
      capturedAt: simulatedStart.add(Duration(seconds: second)),
      persistedAt: simulatedStart,
      activityType: TrackingActivityType.unknown,
      activityConfidence: 0,
      motionState: MotionState.unknown,
      isMocked: false,
      mockDetectionAvailable: true,
      accepted: rejected == null,
      rejectionReason: rejected,
      qualityFlags: TrackPointQualityFlag.none,
    );

TrackStop _stop(int from, int to) => TrackStop(
      id: 'stop',
      trackId: 'track',
      segmentId: 'segment',
      kind: TrackStopKind.dwell,
      latitude: simulatedLatitude,
      longitude: longitudeOf(0),
      centreSigmaMeters: 3,
      radiusMeters: 25,
      startedAt: simulatedStart.add(Duration(seconds: from)),
      lastSeenAt: simulatedStart.add(Duration(seconds: to)),
      endedAt: simulatedStart.add(Duration(seconds: to)),
      evidenceCount: 3,
      qualityPolicyVersion: 5,
    );

void main() {
  test('good speeds measure the way, whatever the positions do', () {
    final distance = DopplerDistance.ofRoute(<TrackPoint>[
      for (var i = 0; i <= 10; i += 1)
        _point(i * 5, east: i * 6.5 + (i.isEven ? 4 : -4), speed: 1.3),
    ]);
    expect(distance.meters, closeTo(65, 0.01));
    expect(distance.straightMeters, 0);
    expect(distance.measuredMeters, greaterThan(70));
    expect(distance.errorMeters,
        closeTo(distance.measuredMeters - distance.meters, 0.01),
        reason: 'the two numbers differ by more than 3 %');
  });

  test('a speed below half a metre per second is standing still', () {
    final distance = DopplerDistance.ofRoute(<TrackPoint>[
      for (var i = 0; i <= 10; i += 1)
        _point(i * 5, east: i.isEven ? 3 : -3, speed: 0.4),
    ]);
    expect(distance.meters, 0);
    expect(distance.measuredMeters, closeTo(60, 0.1));
  });

  test('a leg without good speeds counts by its straight line', () {
    double length(
      double speed,
      double? accuracy, {
      int seconds = 10,
      double east = 90,
    }) =>
        DopplerDistance.leg(<TrackPoint>[
          _point(0, east: 0, speed: speed, speedAccuracy: accuracy),
          _point(seconds, east: east, speed: speed, speedAccuracy: accuracy),
        ]).meters;
    expect(length(10, 0.6), closeTo(100, 0.01));
    expect(length(10, 2.5), closeTo(100, 0.01), reason: '25 % of the speed');
    expect(length(10, 2.6), closeTo(90, 0.1));
    expect(length(1.3, 0.7), closeTo(90, 0.1));
    expect(length(10, null), closeTo(90, 0.1));
    expect(length(10, 0.4, seconds: 15), closeTo(150, 0.01));
    expect(length(10, 0.4, seconds: 16), closeTo(90, 0.1),
        reason: 'more than 15 s apart');
  });

  test('the speeds of held fixes count, those of poor ones do not', () {
    List<TrackPoint> route(String reason) => <TrackPoint>[
          _point(0, east: 0, speed: 2),
          _point(5, east: 10, speed: 4, rejected: reason),
          _point(10, east: 20, speed: 2),
        ];
    for (final reason in const <String>[
      FixQualityIssue.stationaryHold,
      FixQualityIssue.stationaryOutlier,
      KinematicPolicy.kinematicOutlierReason,
    ]) {
      expect(DopplerDistance.ofRoute(route(reason)).meters, closeTo(30, 0.01));
    }
    expect(DopplerDistance.ofRoute(route('poor_accuracy')).meters,
        closeTo(20, 0.01));
  });

  test('walking about inside a stop is no way travelled', () {
    final points = <TrackPoint>[
      _point(0, east: 0, speed: 1),
      for (var second = 10; second < 400; second += 10)
        _point(second,
            east: second % 20 == 0 ? 5 : -5,
            speed: 1,
            rejected: FixQualityIssue.stationaryHold),
      _point(400, east: 30, speed: 1),
      _point(410, east: 40, speed: 1),
    ];
    final paused = DopplerDistance.ofRoute(points);
    expect(paused.meters, closeTo(410, 0.01));
    final stopped =
        DopplerDistance.ofRoute(points, stops: <TrackStop>[_stop(0, 395)]);
    expect(stopped.straightMeters, closeTo(30, 0.1));
    expect(stopped.dopplerMeters, closeTo(10, 0.01));
  });

  test('segments are not joined and legs add up', () {
    final first = <TrackPoint>[
      _point(0, east: 0, speed: 5),
      _point(5, east: 24, speed: 5),
      _point(40, east: 200, speed: 5),
    ];
    final second = <TrackPoint>[
      _point(100, east: 900, speed: 5, segment: 'next'),
      _point(105, east: 926, speed: 5, segment: 'next'),
    ];
    final whole = DopplerDistance.ofRoute(<TrackPoint>[...first, ...second]);
    final sum = DopplerDistance.leg(first.sublist(0, 2)) +
        DopplerDistance.leg(first.sublist(1)) +
        DopplerDistance.leg(second);
    expect(whole.dopplerMeters, closeTo(50, 0.01));
    expect(whole.straightMeters, closeTo(176, 0.2));
    expect(whole.measuredMeters, closeTo(226, 0.2));
    expect(sum.dopplerMeters, whole.dopplerMeters);
    expect(sum.straightMeters, whole.straightMeters);
    expect(sum.measuredMeters, whole.measuredMeters);
    expect(whole.errorMeters, closeTo(0.03 * 50 + 0.07 * 176, 0.05));
  });
}
