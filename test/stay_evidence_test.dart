import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/domain/kinematic_policy.dart';
import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// What counts as evidence for a stay at a place, and what does not: poor
// fixes elsewhere, fixes that agree in their error, readings Android sends
// without the activity permission. Generated coordinates only.

/// A fix [second] seconds into the route, in metres from the place at 0, 0.
LocationSample _fix(
  num second, {
  double east = 0,
  double north = 0,
  double accuracy = 5,
  double? speed,
  double? speedAccuracy,
  ActivitySnapshot? activity,
  List<ActivitySnapshot> readings = const <ActivitySnapshot>[],
  String generation = 'generation',
}) {
  final at = _at(second);
  return LocationSample(
    latitude: latitudeOf(north),
    longitude: longitudeOf(east),
    capturedAt: at,
    horizontalAccuracy: accuracy,
    verticalAccuracy: 3,
    speed: speed,
    speedAccuracy: speedAccuracy,
    provider: 'fused',
    trackId: 'track',
    capturedActivity: activity,
    activityReadings: readings,
    nativeReceivedAt: at.add(const Duration(milliseconds: 200)),
    providerTimeDeltaMsAtReceipt: 200,
    captureGenerationId: generation,
    monotonicDomainId: 'boot',
    nativeLifecycle: TrackerLifecycle.tracking,
    samplingProfile: SamplingProfile.moving,
    mockDetectionAvailable: true,
  );
}

DateTime _at(num second) =>
    simulatedStart.add(Duration(milliseconds: (second * 1000).round()));

ActivitySnapshot _reading(
  TrackingActivityType type,
  num second, [
  int confidence = 100,
]) =>
    ActivitySnapshot(
      type: type,
      confidence: confidence,
      recordedAt: _at(second),
      source: 'android_activity_recognition',
    );

ActivitySnapshot _still(num second) =>
    _reading(TrackingActivityType.stationary, second);

ActivitySnapshot _riding(num second) =>
    _reading(TrackingActivityType.inVehicle, second, 90);

ActivitySnapshot _unknown(num second) =>
    _reading(TrackingActivityType.unknown, second, 40);

ActivitySnapshot _walking(num second) =>
    _reading(TrackingActivityType.walking, second);

/// A reading of Core Motion, which reports changes only: the newest one is
/// attached to every fix until the next change.
ActivitySnapshot _coreMotion(TrackingActivityType type, num second) =>
    ActivitySnapshot(
      type: type,
      confidence: 100,
      recordedAt: _at(second),
      source: 'ios_core_motion_activity',
    );

RouteRecorder _recorder([int? restartEvery]) =>
    RouteRecorder(startedAt: simulatedStart, restartEvery: restartEvery);

/// Stands at the place with a measured standstill and still readings.
void _stand(
  RouteRecorder route, {
  int from = 0,
  required int until,
  double east = 0,
  String generation = 'generation',
}) {
  for (var second = from; second <= until; second += 20) {
    route.add(_fix(
      second,
      east: east + (second % 40 == 0 ? 2 : -2),
      speed: 0.1,
      speedAccuracy: 0.3,
      activity: _still(second),
      generation: generation,
    ));
  }
}

String _decisions(RouteRecorder route) => route.points
    .map((point) => '${point.accepted}/${point.rejectionReason}')
    .join(',');

void main() {
  group('poor fixes after a stop', () {
    // Ten minutes at a place, then away at 10 m/s with fixes every 5 s.
    const leftAt = 600;

    void ride(
      RouteRecorder route, {
      required int left,
      required int poorSeconds,
      double accuracy = 45,
    }) {
      for (var second = 5; second <= poorSeconds + 30; second += 5) {
        final poor = second <= poorSeconds;
        route.add(_fix(
          left + second,
          east: second * 10.0,
          accuracy: poor ? accuracy : 5,
          speed: 10,
          speedAccuracy: poor ? 4 : 0.5,
          activity: _riding(left + second),
        ));
      }
    }

    for (final (poorSeconds, accuracy) in <(int, double)>[
      (60, 45),
      (420, 45),
      (900, 45),
      // Cell-tower fixes may be anywhere, so they prove no place either.
      (420, 1500),
    ]) {
      test(
          'never make the next good fix impossible '
          '($poorSeconds s, ± ${accuracy.round()} m)', () {
        final route = _recorder();
        _stand(route, until: leftAt);
        expect(route.openStop, isNotNull);
        ride(route, left: leftAt, poorSeconds: poorSeconds, accuracy: accuracy);

        expect(route.splits, isEmpty);
        expect(
          route.distanceMeters,
          closeTo((poorSeconds + 30) * 10, 60),
          reason: 'the way with poor fixes counts',
        );
        expect(route.openStop, isNull);
        // The stop ends with the last fix that can be at the place.
        final end = secondsOf(route.stops.single.endedAt!) - leftAt;
        expect(end, inInclusiveRange(0, accuracy > 100 ? 160 : 15));
      });
    }

    test('belong to the stop only while it is being left', () {
      final route = _recorder();
      _stand(route, until: leftAt);
      ride(route, left: leftAt, poorSeconds: 420);
      final poor = route.points
          .where((point) => point.rejectionReason == 'poor_accuracy')
          .toList();
      expect(poor, hasLength(84));
      for (final point in poor) {
        // The last fix that can be at the place comes 10 s after leaving it.
        final since = secondsOf(point.capturedAt) - leftAt - 10;
        expect(
          point.qualityFlags & TrackPointQualityFlag.duringStop != 0,
          since < 60,
          reason: 'a poor fix ${since.round()} s after the last at the place',
        );
      }
    });

    test('do not turn a short pause into a stop', () {
      final route = _recorder();
      for (var second = 0; second < 60; second += 5) {
        route.add(_fix(
          second,
          east: (second - 60) * 1.25,
          speed: 1.25,
          speedAccuracy: 0.2,
          activity: _reading(TrackingActivityType.walking, second),
        ));
      }
      _stand(route, from: 60, until: 240);
      ride(route, left: 240, poorSeconds: 600);
      expect(route.stops, isEmpty, reason: 'three minutes are no stop');
    });

    test('at the place still extend its stop', () {
      final route = _recorder();
      _stand(route, until: leftAt);
      for (var second = leftAt + 20; second <= 1800; second += 20) {
        route.add(_fix(
          second,
          east: second % 40 == 0 ? 40 : -35,
          accuracy: 45,
          activity: _still(second),
        ));
      }
      expect(route.openStop!.lastSeenAt, _at(1800));
    });
  });

  group('GPS errors at a stop', () {
    test('that agree with each other do not split it', () {
      final route = _recorder();
      _stand(route, until: 1200);
      // Reception comes back an hour later, first 60 to 90 m off.
      for (final (index, (east, north, speed))
          in const <(double, double, double)>[
        (62, 30, 1.8),
        (70, 35, 2.1),
        (81, 38, 1.2),
        (74, 45, 2.4),
      ].indexed) {
        route.add(_fix(
          4800 + index * 5,
          east: east,
          north: north,
          accuracy: 11,
          speed: speed,
          speedAccuracy: 2.6,
          activity: _still(1200),
        ));
      }
      for (var second = 4820; second <= 5400; second += 20) {
        route.add(_fix(
          second,
          east: second % 40 == 0 ? 2 : -2,
          speed: 0.1,
          speedAccuracy: 0.3,
          activity: _still(1200),
        ));
      }
      expect(route.stops, hasLength(1));
      expect(route.openStop, isNotNull);
      expect(route.distanceMeters, 0);
    });

    for (final (meters, silentMinutes) in const <(double, int)>[
      (400, 30),
      (5000, 30),
      (5000, 180),
    ]) {
      test(
          'are told apart from a move the phone slept through '
          '(${meters.round()} m, $silentMinutes min)', () {
        final route = _recorder();
        _stand(route, until: 1200);
        final back = 1200 + silentMinutes * 60;
        _stand(route, from: back, until: back + 1200, east: meters);
        expect(route.stops, hasLength(2));
        final (first, second) = (route.stops.first, route.stops.last);
        expect(secondsOf(first.endedAt!), inInclusiveRange(1200, 1260),
            reason: 'the first stop ends with its last evidence');
        expect(secondsOf(second.startedAt), inInclusiveRange(back, back + 120));
        expect(
          metersBetween(
            placeOf(second.latitude, second.longitude),
            (east: meters, north: 0),
          ),
          lessThan(10),
        );
      });
    }

    test('are told apart from a short pause left while the phone slept', () {
      final route = _recorder();
      _stand(route, until: 60);
      // 300 m on, standing again.
      _stand(route, from: 160, until: 800, east: 300);
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(160, 260));
      expect(placeOf(stop.latitude, stop.longitude).east, closeTo(300, 10));
      expect(route.distanceMeters, closeTo(300, 10));
    });
  });

  group('the end of a stop', () {
    test('comes with the first fix that cannot be at its place', () {
      final route = _recorder();
      _stand(route, until: 600);
      // A walk away whose Doppler speed proves nothing.
      for (var second = 605; second <= 800; second += 5) {
        route.add(_fix(
          second,
          east: (second - 600) * 1.3,
          speed: 1.3,
          speedAccuracy: 1.8,
          activity: _unknown(second),
        ));
      }
      final departure = route.accepted
          .firstWhere((point) => secondsOf(point.capturedAt) > 600);
      expect(secondsOf(departure.capturedAt), greaterThan(660));
      expect(
          secondsOf(route.stops.single.endedAt!), inInclusiveRange(645, 660));
    });

    test('is the same for a stop only recognised as it is left', () {
      // A few seconds more than the minimum, by the last fixes alone.
      final route = _recorder();
      for (var second = 0; second <= 60; second += 5) {
        route.add(_fix(second,
            east: (second - 60) * 8,
            speed: 8,
            speedAccuracy: 0.5,
            activity: _riding(second)));
      }
      for (var second = 65; second <= 325; second += 20) {
        route.add(_fix(second,
            east: second % 40 == 5 ? 2 : -2,
            speed: 0.1,
            speedAccuracy: 0.3,
            activity: _unknown(second)));
      }
      expect(route.stops, isEmpty, reason: 'not five minutes yet');
      for (var second = 365; second <= 380; second += 5) {
        route.add(_fix(second,
            east: 100 + (second - 365) * 8,
            speed: 8,
            speedAccuracy: 2.2,
            activity: _riding(second)));
      }
      expect(route.points[route.points.length - 4].accepted, isFalse,
          reason: 'its speed proves nothing yet');
      expect(route.points[route.points.length - 3].accepted, isTrue);
      expect(secondsOf(route.stops.single.endedAt!), 365);
    });

    test('is not moved forward by fixes that stay away for long', () {
      final route = _recorder();
      _stand(route, until: 600);
      _errorsAt(route, east: 110, from: 615, until: 700);
      for (var second = 1700; second <= 1760; second += 5) {
        route.add(_fix(
          second,
          east: 130 + (second - 1700) * 10,
          speed: 10,
          speedAccuracy: 0.5,
          activity: _riding(second),
        ));
      }
      expect(route.stops, hasLength(1));
      expect(secondsOf(route.stops.single.endedAt!), 1700);
    });
  });

  group('a gap', () {
    test('is none where a fix after the silence was still at the place', () {
      final route = _recorder();
      _stand(route, until: 120);
      route.add(_fix(400, east: 3, speed: 0.1, speedAccuracy: 0.6));
      // The provider catches up with a ride that had begun.
      for (final (second, east) in const <(int, double)>[
        (415, 250),
        (420, 265),
        (425, 280),
        (430, 296),
        (435, 311),
      ]) {
        route.add(_fix(
          second,
          east: east,
          speed: 3,
          speedAccuracy: 2,
          activity: _riding(second),
        ));
      }
      expect(route.accepted.length, greaterThan(1));
      expect(route.stops, hasLength(1));
      expect(route.visibleGaps, 0);
    });
  });

  group('still readings', () {
    test('are not cancelled by an unknown one', () {
      final route = _recorder();
      _stand(route, until: 100);
      for (final (index, east) in const <double>[55, 62, 70, 78].indexed) {
        final second = 106 + index * 6;
        route.add(_fix(
          second,
          east: east,
          readings: <ActivitySnapshot>[_still(second - 5)],
          activity: _unknown(second - 1),
        ));
      }
      expect(route.accepted, hasLength(1),
          reason: 'only the fix the pause is anchored on');
    });

    test('start a pause though the fixes still drift', () {
      final route = _recorder();
      for (var second = 0; second <= 60; second += 5) {
        route.add(_fix(
          second,
          east: (second - 60) * 1.3,
          speed: 1.3,
          speedAccuracy: 0.3,
          activity: _reading(TrackingActivityType.walking, second),
        ));
      }
      final walked = route.accepted.length;
      for (var second = 100; second <= 130; second += 5) {
        route.add(_fix(
          second,
          east: (second - 100) * 0.6,
          speed: 0.6,
          speedAccuracy: 0.6,
          activity: _still(100),
        ));
      }
      expect(route.accepted.length, lessThanOrEqualTo(walked + 1));
    });
  });

  test('two phones that report 19.9 and 20.1 s apart leave a stop together',
      () {
    final departures = <int>[
      for (final interval in const <double>[19.9, 20.1])
        () {
          final route = _recorder();
          for (var index = 0; index <= 30; index += 1) {
            route.add(_fix(
              index * interval,
              east: index.isEven ? 2 : -2,
              speed: 0.1,
              speedAccuracy: 0.3,
              activity: _still(index * interval),
            ));
          }
          for (var index = 1; index <= 6; index += 1) {
            final second = 30 * interval + interval + (index - 1) * 5;
            route.add(_fix(
              second,
              east: 120 + (index - 1) * 40,
              speed: 8,
              speedAccuracy: 2.2,
              activity: _riding(second),
            ));
          }
          return route.points.indexWhere((point) => point.accepted, 1);
        }(),
    ];
    expect(departures, <int>[31, 31]);
  });

  for (final every in const <int>[5, 10]) {
    test('a pause moves to the place its fixes agree on (every $every s)', () {
      // One fix short of the place starts the pause, 40 m from where the
      // phone then stands. With a fix every 5 s the three newest span only
      // 10 s, too short to tell.
      final route = _recorder();
      for (var second = 0; second <= 60; second += 5) {
        route.add(_fix(second,
            east: (second - 60) * 1.3 - 40, speed: 1.3, speedAccuracy: 0.3));
      }
      route.add(_fix(65, east: -39, speed: 0.1, speedAccuracy: 0.3));
      expect(route.points.last.accepted, isFalse, reason: 'a pause began');
      for (var second = 100; second <= 700; second += every) {
        route.add(_fix(second,
            east: 2 * math.sin(second / 30), speed: 0.2, speedAccuracy: 0.5));
      }
      final stop = route.openStop;
      expect(stop, isNotNull);
      expect(
        metersBetween(
          placeOf(stop!.latitude, stop.longitude),
          (east: 0, north: 0),
        ),
        lessThan(5),
      );
    });
  }

  test('a restart keeps the centre of a stay that continues a visit', () {
    List<LocationSample> scenario() {
      final fixes = <LocationSample>[
        for (var second = 0; second <= 400; second += 20)
          _fix(second,
              east: second % 40 == 0 ? 2 : -2,
              speed: 0.1,
              speedAccuracy: 0.3,
              activity: _still(second)),
        // On to another part of the place, 70 m away.
        for (var second = 405; second <= 450; second += 5)
          _fix(second,
              east: (second - 400) * 1.5,
              speed: 1.5,
              speedAccuracy: 0.2,
              activity: _reading(TrackingActivityType.walking, second)),
        for (var second = 470; second <= 1210; second += 20)
          _fix(second,
              // Now and then at the far edge of it.
              east: second % 100 == 10 ? 93 : 71,
              speed: 0.1,
              speedAccuracy: 0.3,
              activity: _still(second)),
      ];
      return fixes;
    }

    final straight = _recorder();
    scenario().forEach(straight.add);
    expect(straight.stops, hasLength(1), reason: 'one visit');
    final restarted = _recorder(1);
    scenario().forEach(restarted.add);
    expect(_decisions(restarted), _decisions(straight));
  });

  group('a stop the phone was silent through', () {
    // A ride reaches the place at second 100 and leaves it at second 520. The
    // readings follow half a minute late, and no fix comes from indoors.
    const reached = 100;
    const left = 520;

    RouteRecorder arrived({
      required double speedAccuracy,
      double speed = 8,
      int lastFix = reached + 15,
    }) {
      final route = _recorder();
      for (var second = 0; second <= lastFix; second += 5) {
        final riding = second <= reached;
        route.add(_fix(
          second,
          east: riding ? (second - reached) * speed : 3,
          speed: riding ? speed : 0.1,
          speedAccuracy: speedAccuracy,
          activity: _riding(second),
        ));
      }
      return route;
    }

    List<ActivitySnapshot> late({int stillFrom = reached + 45}) =>
        <ActivitySnapshot>[
          _riding(reached + 20),
          _riding(reached + 32),
          for (var second = stillFrom; second < left - 5; second += 15)
            _still(second),
        ];

    void rideOn(RouteRecorder route, {required double speedAccuracy}) {
      for (var second = left + 5; second <= left + 60; second += 5) {
        route.add(_fix(
          second,
          east: (second - left) * 8 + 10,
          speed: 8,
          speedAccuracy: speedAccuracy,
          activity: _riding(second),
        ));
      }
    }

    void expectStop(RouteRecorder route) {
      final stop = route.stops.single;
      expect(
        secondsOf(stop.startedAt),
        inInclusiveRange(reached - 5, reached + 60),
      );
      expect(secondsOf(stop.endedAt!), inInclusiveRange(left - 20, left + 30));
    }

    test('is not left by the readings of the arrival', () {
      final route = arrived(speedAccuracy: 0.4);
      expect(route.points.last.accepted, isFalse, reason: 'a pause began');
      route.add(_fix(left + 3,
          east: 32,
          speed: 8,
          speedAccuracy: 0.4,
          activity: _still(left - 10),
          readings: late()));
      rideOn(route, speedAccuracy: 0.4);
      expectStop(route);
    });

    test('is found where only the fixes show the arrival', () {
      final route = arrived(speedAccuracy: 1.8);
      expect(route.points.last.accepted, isTrue, reason: 'no pause yet');
      route.add(_fix(left + 3,
          east: 32,
          speed: 8,
          speedAccuracy: 1.2,
          activity: _still(left - 10),
          readings: late()));
      rideOn(route, speedAccuracy: 1.8);
      expectStop(route);
    });

    test('is found though the first fix after it had to be confirmed', () {
      final route = arrived(speedAccuracy: 1.8);
      final first = route.add(_fix(left + 3,
          east: 36,
          speed: 8,
          speedAccuracy: 1.8,
          activity: _still(left - 10),
          readings: late()));
      expect(first.rejectionReason, KinematicPolicy.kinematicOutlierReason);
      rideOn(route, speedAccuracy: 1.8);
      expectStop(route);
    });

    test('is none where the ride went on into the silence', () {
      // The last fix is 80 m before the place and still riding; the next one
      // is back there, as on a way out and back.
      final route = arrived(speedAccuracy: 1.8, lastFix: reached - 10);
      route.add(_fix(left + 1,
          east: -80,
          speed: 8,
          speedAccuracy: 1.2,
          activity: _riding(left),
          readings: <ActivitySnapshot>[
            for (var second = reached; second < left; second += 15)
              _riding(second),
          ]));
      rideOn(route, speedAccuracy: 1.8);
      expect(route.stops, isEmpty);
    });

    test('is none here where the phone stood still elsewhere', () {
      // Riding for two more minutes, still for four, then back.
      final route = arrived(speedAccuracy: 1.8, lastFix: reached - 10);
      route.add(_fix(left + 1,
          east: 420,
          speed: 8,
          speedAccuracy: 1.2,
          activity: _riding(left),
          readings: <ActivitySnapshot>[
            for (var second = reached; second < reached + 120; second += 15)
              _riding(second),
            for (var second = reached + 120; second < left; second += 15)
              _still(second),
          ]));
      rideOn(route, speedAccuracy: 1.8);
      expect(route.stops, isEmpty);
    });

    test('decides the same after a restart at any fix', () {
      for (final speedAccuracy in const <double>[0.4, 1.8]) {
        List<LocationSample> scenario() => <LocationSample>[
              for (var second = 0; second <= reached + 15; second += 5)
                _fix(second,
                    east: second <= reached ? (second - reached) * 8.0 : 3,
                    speed: second <= reached ? 8 : 0.1,
                    speedAccuracy: speedAccuracy,
                    activity: _riding(second)),
              _fix(left + 3,
                  east: 36,
                  speed: 8,
                  speedAccuracy: speedAccuracy,
                  activity: _still(left - 10),
                  readings: late()),
              for (var second = left + 5; second <= left + 60; second += 5)
                _fix(second,
                    east: (second - left) * 8.0 + 10,
                    speed: 8,
                    speedAccuracy: speedAccuracy,
                    activity: _riding(second)),
            ];
        final straight = _recorder();
        scenario().forEach(straight.add);
        expect(straight.stops, hasLength(1));
        final restarted = _recorder(1);
        scenario().forEach(restarted.add);
        expect(_decisions(restarted), _decisions(straight));
        expect(
            restarted.stops.single.startedAt, straight.stops.single.startedAt);
        expect(restarted.stops.single.endedAt, straight.stops.single.endedAt);
      }
    });
  });

  group('visits around a ride the phone missed', () {
    test('two places a short silent ride apart are two stops', () {
      final route = _recorder();
      _stand(route, until: 1200);
      _stand(route, from: 1280, until: 2480, east: 1000);
      expect(route.stops, hasLength(2));
      expect(
          secondsOf(route.stops.first.endedAt!), inInclusiveRange(1200, 1280));
      expect(
          placeOf(route.stops.last.latitude, route.stops.last.longitude).east,
          closeTo(1000, 20));
    });

    for (final speedAccuracy in const <double>[0.5, 2]) {
      test(
          'a visit is not put where the ride to it last had a fix '
          '(± $speedAccuracy m/s)', () {
        final route = _recorder();
        for (var second = 0; second <= 115; second += 5) {
          final good = second <= 40 || second >= 110;
          route.add(_fix(second,
              east: second * 12,
              accuracy: second <= 40
                  ? 5
                  : good
                      ? 12
                      : 45,
              speed: 12,
              speedAccuracy: second <= 40
                  ? 0.5
                  : good
                      ? speedAccuracy
                      : 4,
              activity: _riding(second)));
        }
        route.add(_fix(2000,
            east: 2420,
            speed: 10,
            speedAccuracy: 0.5,
            activity: _riding(1998),
            readings: <ActivitySnapshot>[
              for (var second = 120; second < 195; second += 10)
                _riding(second),
              for (var second = 200; second < 1990; second += 15)
                _still(second),
              _riding(1995),
            ]));
        expect(route.stops, isEmpty);
      });
    }

    test('a visit after two minutes of riding is not put at the last light',
        () {
      // Waiting at a light when the fixes stop, then two minutes of riding.
      final route = _recorder();
      for (var second = 0; second <= 60; second += 5) {
        final riding = second < 60;
        route.add(_fix(second,
            east: riding ? (second - 60) * 8 : -10,
            speed: riding ? 8 : 0.2,
            speedAccuracy: riding ? 0.5 : 0.3,
            activity: _riding(second)));
      }
      route.add(_fix(2000,
          east: 1500,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(1998),
          readings: <ActivitySnapshot>[
            for (var second = 70; second < 190; second += 10) _riding(second),
            for (var second = 200; second < 1990; second += 15) _still(second),
            _riding(1995),
          ]));
      expect(route.stops, isEmpty);
    });

    test('a visit is not put where poor fixes had already left', () {
      // The last good fix is slow; the poor ones after it are at the visit.
      final route = _recorder();
      for (var second = 0; second <= 60; second += 5) {
        route.add(_fix(second,
            east: (second - 60) * 8,
            speed: second < 60 ? 8 : 0.6,
            speedAccuracy: 0.4,
            activity: _riding(second)));
      }
      for (var second = 90; second <= 1890; second += 30) {
        route.add(_fix(second,
            east: 300, accuracy: 60, activity: _still(math.max(second, 100))));
      }
      route.add(_fix(1900,
          east: 330,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(1898),
          readings: <ActivitySnapshot>[_riding(1893)]));
      expect(
        route.stops.where(
            (stop) => placeOf(stop.latitude, stop.longitude).east.abs() < 100),
        isEmpty,
      );
    });

    test('a stop ends before a ride and a visit the phone slept through', () {
      final route = _recorder();
      _stand(route, until: 1200);
      route.add(_fix(3000,
          east: 5000,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(2998),
          readings: <ActivitySnapshot>[
            for (var second = 1500; second < 1800; second += 15)
              _riding(second),
            for (var second = 1800; second < 2980; second += 15) _still(second),
            _riding(2985),
          ]));
      expect(
          secondsOf(route.stops.single.endedAt!), inInclusiveRange(1200, 1500));
    });

    test('walking inside a building does not end it before the ride', () {
      final route = _recorder();
      _stand(route, until: 1200);
      ActivitySnapshot walking(int second) =>
          _reading(TrackingActivityType.walking, second);
      route.add(_fix(3000,
          east: 5000,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(2998),
          readings: <ActivitySnapshot>[
            for (var second = 1500; second < 1560; second += 15)
              walking(second),
            for (var second = 1560; second < 2400; second += 15) _still(second),
            for (var second = 2400; second < 2980; second += 15)
              _riding(second),
          ]));
      expect(
          secondsOf(route.stops.single.endedAt!), inInclusiveRange(2380, 2430));
    });

    test('a red light before a ride and a visit is no stop', () {
      final route = _recorder();
      for (var second = 0; second <= 60; second += 5) {
        route.add(_fix(second,
            east: (second - 60) * 8,
            speed: 8,
            speedAccuracy: 0.5,
            activity: _riding(second)));
      }
      for (var second = 65; second <= 100; second += 5) {
        route.add(_fix(second,
            speed: 0.1, speedAccuracy: 0.3, activity: _riding(second)));
      }
      route.add(_fix(1900,
          east: 3000,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(1898),
          readings: <ActivitySnapshot>[
            for (var second = 110; second < 400; second += 15) _riding(second),
            for (var second = 400; second < 1880; second += 15) _still(second),
            _riding(1885),
          ]));
      expect(route.stops, isEmpty);
    });

    test('an hour underground is a stop, left by the way it came', () {
      final route = _recorder();
      for (var second = 0; second <= 100; second += 5) {
        route.add(_fix(second,
            east: (second - 100) * 5,
            speed: 5,
            speedAccuracy: 0.5,
            activity: _riding(second)));
      }
      route.add(_fix(3700,
          east: -20,
          speed: 4,
          speedAccuracy: 0.5,
          activity: _riding(3698),
          readings: <ActivitySnapshot>[
            _riding(110),
            _riding(125),
            for (var second = 200; second < 3600; second += 20) _still(second),
            _riding(3685),
          ]));
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(100, 260));
      expect(secondsOf(stop.endedAt!), inInclusiveRange(3590, 3700));
    });

    test('a visit with only poor fixes and mixed readings is a stop', () {
      final route = _recorder();
      ActivitySnapshot walking(int second, [int confidence = 100]) =>
          _reading(TrackingActivityType.walking, second, confidence);
      for (var i = 0; i < 60; i += 1) {
        route.add(_fix(i * 5,
            east: (i - 59) * 6.5,
            speed: 1.3,
            speedAccuracy: 0.3,
            activity: walking(i * 5)));
      }
      for (var second = 320; second <= 880; second += 20) {
        route.add(_fix(second,
            east: 25 * math.sin(second / 37),
            north: 20 * math.cos(second / 53),
            accuracy: 45,
            activity: switch (second ~/ 20 % 4) {
              0 || 1 => walking(second, 70),
              2 => _unknown(second),
              _ => _still(second),
            }));
      }
      for (var second = 900; second <= 1200; second += 5) {
        route.add(_fix(second,
            east: (second - 900) * 1.3,
            speed: 1.3,
            speedAccuracy: 0.3,
            activity: walking(second)));
      }
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(280, 360));
      expect(secondsOf(stop.endedAt!), inInclusiveRange(840, 940));
    });

    test('a stay on the Low preset is left by network fixes', () {
      final route = RouteRecorder(
          config: const TrackingConfig(accuracy: TrackingAccuracy.low),
          startedAt: simulatedStart);
      for (final second in <int>[0, 20, 40]) {
        route.add(_fix(second,
            speed: 0.1, speedAccuracy: 0.3, activity: _still(second)));
      }
      for (var second = 60; second <= 660; second += 20) {
        route.add(LocationSample(
          latitude: latitudeOf(0),
          longitude: longitudeOf((second - 40) * 10),
          capturedAt: _at(second),
          horizontalAccuracy: 40,
          provider: 'fused',
          trackId: 'track',
          capturedActivity: _riding(second),
          nativeReceivedAt: _at(second + 0.2),
          captureGenerationId: 'generation',
          monotonicDomainId: 'boot',
        ));
      }
      expect(route.accepted.length, greaterThan(20));
    });

    test('a ride back towards the stop is recorded', () {
      final route = _recorder();
      _stand(route, until: 600);
      for (var second = 3000; second <= 3400; second += 5) {
        route.add(_fix(second,
            east: 5000 - (second - 3000) * 12,
            speed: 12,
            speedAccuracy: 5,
            activity: _riding(second)));
      }
      expect(route.accepted.length, greaterThan(50));
    });

    test('a red light before the first fix is no stop', () {
      final route = _recorder();
      for (var second = 330; second <= 400; second += 5) {
        route.add(_fix(second,
            speed: 0.1,
            speedAccuracy: 0.3,
            activity: _riding(325),
            readings: second > 330
                ? const <ActivitySnapshot>[]
                : <ActivitySnapshot>[
                    for (var at = 10; at < 330; at += 15) _riding(at),
                  ]));
      }
      for (var second = 405; second <= 460; second += 5) {
        route.add(_fix(second,
            east: (second - 400) * 8,
            speed: 8,
            speedAccuracy: 0.5,
            activity: _riding(second)));
      }
      expect(route.stops, isEmpty);
    });

    test('a restart of the capture during a stop does not cut the way out', () {
      final route = _recorder();
      _stand(route, until: 1200);
      _stand(route, from: 1220, until: 3000, generation: 'second');
      for (var second = 3090; second <= 3120; second += 5) {
        route.add(_fix(second,
            east: 900 + (second - 3090) * 10,
            speed: 10,
            speedAccuracy: 0.5,
            activity: _riding(second),
            generation: 'second'));
      }
      expect(route.splits, isEmpty);
      expect(route.distanceMeters, closeTo(1200, 30));
    });

    for (final (name, readings) in <(String, List<ActivitySnapshot>)>[
      // Between two fixes the phone keeps the first and last of equal ones.
      (
        'as Android keeps them',
        <ActivitySnapshot>[
          _riding(1500),
          _riding(1785),
          _still(1800),
          _still(2970),
          _riding(2985),
        ]
      ),
      (
        'as an iPhone reports them',
        <ActivitySnapshot>[
          _coreMotion(TrackingActivityType.inVehicle, 1500),
          _coreMotion(TrackingActivityType.stationary, 1800),
          _coreMotion(TrackingActivityType.inVehicle, 2985),
        ]
      ),
      (
        'with a red light on the way',
        <ActivitySnapshot>[
          _riding(1500),
          _riding(1530),
          _still(1545),
          _still(1590),
          _riding(1605),
          _riding(1785),
          _still(1800),
          _still(2970),
          _riding(2985),
        ]
      ),
      (
        'after a walk to the car',
        <ActivitySnapshot>[
          _still(1220),
          _still(1385),
          _walking(1400),
          _walking(1440),
          _riding(1500),
          _riding(1785),
          _still(1800),
          _still(2970),
          _riding(2985),
        ]
      ),
    ]) {
      test('a stop ends where the first ride began, $name', () {
        final route = _recorder();
        _stand(route, until: 1200);
        route.add(_fix(3000,
            east: 5000,
            speed: 8,
            speedAccuracy: 0.5,
            activity: readings.last,
            readings: readings));
        expect(secondsOf(route.stops.single.endedAt!),
            inInclusiveRange(1385, 1500));
      });
    }

    test('a stay without a fix is found before a ride and another visit', () {
      final route = _recorder();
      for (var second = 0; second <= 115; second += 5) {
        final riding = second <= 100;
        route.add(_fix(second,
            east: riding ? (second - 100) * 8 : 3,
            speed: riding ? 8 : 0.1,
            speedAccuracy: 1.8,
            activity: _riding(second)));
      }
      route.add(_fix(4000,
          east: 6000,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(3998),
          readings: <ActivitySnapshot>[
            _still(145),
            _still(985),
            _riding(1000),
            _riding(1600),
            _still(1615),
            _still(3900),
            _riding(3915),
            _riding(3990),
          ]));
      final stop = route.stops.single;
      expect(placeOf(stop.latitude, stop.longitude).east, closeTo(0, 40));
      expect(secondsOf(stop.startedAt), inInclusiveRange(100, 150));
      expect(secondsOf(stop.endedAt!), inInclusiveRange(985, 1000));
    });

    test('two riding readings on a desk do not end a stop', () {
      final route = _recorder();
      _stand(route, until: 1200);
      route.add(_fix(5000,
          east: 900,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(4998),
          readings: <ActivitySnapshot>[
            _still(1220),
            _still(2000),
            _riding(2015),
            _riding(2030),
            _still(2045),
            _still(4885),
            _riding(4900),
            _riding(4990),
          ]));
      expect(
          secondsOf(route.stops.single.endedAt!), inInclusiveRange(4885, 4900));
    });

    test('an iPhone that still says riding on arrival has not left again', () {
      final route = _recorder();
      ActivitySnapshot riding() =>
          _coreMotion(TrackingActivityType.inVehicle, 0);
      for (var second = 0; second <= 115; second += 5) {
        final moving = second <= 100;
        route.add(_fix(second,
            east: moving ? (second - 100) * 8 : 3,
            speed: moving ? 8 : 0.1,
            speedAccuracy: 0.4,
            activity: riding()));
      }
      route.add(_fix(1900,
          east: 900,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _coreMotion(TrackingActivityType.inVehicle, 1790),
          readings: <ActivitySnapshot>[
            _coreMotion(TrackingActivityType.stationary, 240),
            _coreMotion(TrackingActivityType.inVehicle, 1790),
          ]));
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(95, 240));
      expect(secondsOf(stop.endedAt!), closeTo(1790, 1));
    });

    test('an hour away with a ride out and back is a gap, not a stay', () {
      // The last fix before the silence rides past, so nothing stood there.
      final route = _recorder();
      for (var second = 0; second <= 100; second += 5) {
        route.add(_fix(second,
            east: (second - 100) * 8,
            speed: 8,
            speedAccuracy: 0.5,
            activity: _riding(second)));
      }
      route.add(_fix(3700,
          east: 10,
          speed: 8,
          speedAccuracy: 0.5,
          activity: _riding(3698),
          readings: <ActivitySnapshot>[
            _riding(110),
            _riding(700),
            _still(715),
            _still(2980),
            _riding(2995),
            _riding(3690),
          ]));
      expect(route.stops, isEmpty);
      expect(route.visibleGaps, 1);
    });

    test('a ride back is recorded without readings too', () {
      final route = _recorder();
      final none = ActivitySnapshot(
        type: TrackingActivityType.unknown,
        confidence: 0,
        recordedAt: _at(0),
        evidenceState: ActivityEvidenceState.unavailable,
        source: 'unavailable',
      );
      for (var second = 0; second <= 1200; second += 20) {
        route.add(_fix(second,
            east: second % 40 == 0 ? 2 : -2,
            speed: 0.1,
            speedAccuracy: 0.3,
            activity: none));
      }
      expect(route.openStop, isNotNull);
      for (var second = 3000; second <= 3400; second += 5) {
        route.add(_fix(second,
            east: 5000 - (second - 3000) * 12,
            speed: 12,
            speedAccuracy: 5,
            activity: none));
      }
      expect(route.accepted.length, greaterThan(45));
    });

    test('GPS errors that hop about a stop while someone walks do not end it',
        () {
      final random = math.Random(7);
      final route = _recorder();
      _stand(route, until: 600);
      for (var second = 610; second <= 1500; second += 10) {
        route.add(_fix(second,
            east: gaussian(random) * 15,
            north: gaussian(random) * 15,
            accuracy: 18,
            speed: 0.4,
            speedAccuracy: 2.5,
            activity: _walking(second)));
      }
      expect(route.stops, hasLength(1));
      expect(route.openStop, isNotNull);
    });

    for (final permission in const <bool>[true, false]) {
      test(
          'a stop on the Low preset ends with network fixes '
          '${permission ? '' : 'and no activity permission'}', () {
        final route = RouteRecorder(
            config: const TrackingConfig(accuracy: TrackingAccuracy.low),
            startedAt: simulatedStart);
        LocationSample network(int second, double east, ActivitySnapshot at) =>
            LocationSample(
              latitude: latitudeOf(0),
              longitude: longitudeOf(east),
              capturedAt: _at(second),
              horizontalAccuracy: 40,
              provider: 'fused',
              trackId: 'track',
              capturedActivity: permission ? at : null,
              nativeReceivedAt: _at(second + 0.2),
              captureGenerationId: 'generation',
              monotonicDomainId: 'boot',
            );
        for (var second = 0; second <= 900; second += 30) {
          route.add(
              network(second, second % 60 == 0 ? 12 : -12, _still(second)));
        }
        for (var second = 920; second <= 1520; second += 20) {
          route.add(network(second, (second - 900) * 10, _riding(second)));
        }
        expect(route.stops, hasLength(1));
        expect(secondsOf(route.stops.single.endedAt!),
            inInclusiveRange(880, 1000));
        expect(route.accepted.length, greaterThan(20));
      });
    }

    test('one moving reading before the first fix does not move its stop', () {
      final route = _recorder();
      for (var second = 200; second <= 700; second += 20) {
        route.add(_fix(second,
            speed: 0.1,
            speedAccuracy: 0.3,
            activity: _still(second),
            readings: second > 200
                ? const <ActivitySnapshot>[]
                : <ActivitySnapshot>[_walking(190)]));
      }
      expect(secondsOf(route.stops.single.startedAt), lessThan(1));
    });

    test('a stop begins where the walk to it ended, before the first fix', () {
      // As the phone keeps them: the first and last reading of the walk.
      final route = _recorder();
      for (var second = 240; second <= 700; second += 20) {
        route.add(_fix(second,
            speed: 0.1,
            speedAccuracy: 0.3,
            activity: _still(second),
            readings: second > 240
                ? const <ActivitySnapshot>[]
                : <ActivitySnapshot>[_walking(10), _walking(200)]));
      }
      expect(secondsOf(route.stops.single.startedAt), closeTo(200, 1));
    });

    test('a restart reads an old still reading as the live route did', () {
      // The iPhone notices the ride minutes late and attaches "still" to
      // every fix until then.
      List<LocationSample> scenario() {
        final still = _coreMotion(TrackingActivityType.stationary, 0);
        return <LocationSample>[
          for (var second = 0; second <= 300; second += 20)
            _fix(second, speed: 0.1, speedAccuracy: 0.3, activity: still),
          for (var second = 305; second <= 900; second += 5)
            _fix(second,
                east: (second - 300) * 3.0,
                speed: 3,
                speedAccuracy: 0.5,
                activity: still),
        ];
      }

      final straight = _recorder();
      scenario().forEach(straight.add);
      final restarted = _recorder(1);
      scenario().forEach(restarted.add);
      expect(_decisions(restarted), _decisions(straight));
      expect(straight.accepted.length, greaterThan(110));
    });
  });

  group('without the activity permission', () {
    // What Android sends then: one reading as capture starts, never available,
    // attached to every fix.
    final refused = SimulatedPhone.refusedReading(simulatedStart);

    // Fixes every 5 s with metres of drift and a Doppler speed measured to
    // 0.4 m/s, which seldom proves a walk.
    List<LocationSample> walk(
      int from,
      int count, {
      required double fromEast,
      required double speed,
    }) =>
        <LocationSample>[
          for (var i = 0; i < count; i += 1)
            _fix(
              from + i * 5,
              east: fromEast + i * 5 * speed + 2.5 * math.sin(i / 5),
              north: 2.5 * math.cos(i / 7),
              speed: speed + 0.12 * math.sin(i * 2.4),
              speedAccuracy: 0.4 + 0.15 * math.sin(i * 1.7),
              activity: refused,
              readings: from + i == 0 ? <ActivitySnapshot>[refused] : const [],
            ),
        ];

    for (final speed in const <double>[0.8, 1.3]) {
      test('a walk keeps its fixes at $speed m/s', () {
        final route = _recorder();
        final fixes = walk(0, 240, fromEast: 0, speed: speed);
        fixes.forEach(route.add);
        expect(
          route.accepted.length,
          greaterThanOrEqualTo((fixes.length * 0.9).round()),
        );
        expect(route.stops, isEmpty);
        expect(route.distanceMeters, closeTo(239 * 5 * speed, 60));
      });
    }

    test('a slow walk goes on after a pause', () {
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 0.8).forEach(route.add);
      const place = 59 * 5 * 0.8;
      for (var second = 300; second < 360; second += 5) {
        route.add(_fix(second,
            east: place, speed: 0.1, speedAccuracy: 0.4, activity: refused));
      }
      walk(360, 90, fromEast: place, speed: 0.8).forEach(route.add);
      expect(route.stops, isEmpty);
      expect(route.distanceMeters, closeTo(place + 89 * 5 * 0.8, 40));
    });

    test('a stop on a walk is found', () {
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 0.8).forEach(route.add);
      const place = 59 * 5 * 0.8;
      for (var second = 300; second < 900; second += 5) {
        route.add(_fix(second,
            east: place + 3 * math.sin(second / 40),
            north: 3 * math.cos(second / 55),
            speed: 0.15,
            speedAccuracy: 0.4,
            activity: refused));
      }
      walk(900, 60, fromEast: place, speed: 0.8).forEach(route.add);
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(270, 360));
      expect(secondsOf(stop.endedAt!), inInclusiveRange(900, 1050));
    });

    test('a stop the phone was silent through is found', () {
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 0.8).forEach(route.add);
      const place = 59 * 5 * 0.8;
      route.add(_fix(300,
          east: place, speed: 0.3, speedAccuracy: 0.6, activity: refused));
      // Indoors for ten minutes. The first fixes outside say neither moving
      // nor standing.
      for (var i = 0; i < 4; i += 1) {
        route.add(_fix(900 + i * 5,
            east: place + i,
            speed: 0.9,
            speedAccuracy: 0.6,
            activity: refused));
      }
      walk(920, 60, fromEast: place + 4, speed: 0.8).forEach(route.add);
      expect(route.stops, hasLength(1));
    });

    test('a stop is found though the phone fell silent as it was reached', () {
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 1.3).forEach(route.add);
      const place = 59 * 5 * 1.3;
      // The way up to the last fix is the way there, and its Doppler speed
      // proves nothing.
      route.add(_fix(300,
          east: place + 2, speed: 1, speedAccuracy: 1.6, activity: refused));
      // Indoors for ten minutes, seen once outside before walking on.
      route.add(_fix(900,
          east: place + 6, speed: 1.2, speedAccuracy: 1.7, activity: refused));
      walk(905, 60, fromEast: place + 12, speed: 1.3).forEach(route.add);
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(285, 345));
      expect(secondsOf(stop.endedAt!), inInclusiveRange(890, 975));
    });

    // Where the phone returns after the silence, in metres past the place
    // the walk reached.
    void returnsAt(RouteRecorder route, double east) {
      for (var i = 0; i < 40; i += 1) {
        route.add(_fix(900 + i * 5,
            east: 59 * 5 * 1.3 + east + i * 6.5,
            speed: 1.5,
            speedAccuracy: 1.7,
            activity: refused));
      }
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(285, 350));
      expect(secondsOf(stop.endedAt!), inInclusiveRange(890, 975));
    }

    test('a silent stop is found with a fix on each side of the place', () {
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 1.3).forEach(route.add);
      route.add(_fix(300,
          east: 59 * 5 * 1.3 + 9,
          speed: 0.6,
          speedAccuracy: 1.9,
          activity: refused));
      returnsAt(route, -20);
    });

    test('a silent stop is found a few steps past the pause before it', () {
      // The pause began 23 m before the place the phone was then silent at.
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 1.3).forEach(route.add);
      for (var i = 0; i < 10; i += 1) {
        route.add(_fix(300 + i * 5,
            east: 59 * 5 * 1.3 + i * 23 / 9,
            speed: i == 0 ? 0.1 : 0.5,
            speedAccuracy: i == 0 ? 0.3 : 1.2,
            activity: refused));
      }
      expect(route.points.last.accepted, isFalse, reason: 'a pause began');
      returnsAt(route, 33);
    });

    test('a stop whose every fix is poor is found', () {
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 1.3).forEach(route.add);
      const place = 59 * 5 * 1.3;
      for (var second = 320; second < 900; second += 20) {
        route.add(_fix(second,
            east: place + 25 * math.sin(second / 20),
            north: 20 * math.cos(second / 30),
            accuracy: 45,
            activity: refused));
      }
      walk(900, 60, fromEast: place, speed: 1.3).forEach(route.add);
      final stop = route.stops.single;
      expect(secondsOf(stop.startedAt), inInclusiveRange(285, 345));
      expect(secondsOf(stop.endedAt!), inInclusiveRange(890, 975));
    });

    test('waiting for minutes without a Doppler speed adds no jitter', () {
      final route = _recorder();
      walk(0, 60, fromEast: 0, speed: 1.3).forEach(route.add);
      const place = 59 * 5 * 1.3;
      final before = route.distanceMeters;
      for (var second = 300; second < 540; second += 5) {
        route.add(_fix(second,
            east: place + 5 * math.sin(second * 1.7),
            north: 5 * math.cos(second * 2.3),
            activity: refused));
      }
      walk(540, 60, fromEast: place, speed: 1.3).forEach(route.add);
      expect(route.stops, isEmpty, reason: 'four minutes are no stop');
      expect(route.distanceMeters - before, closeTo(place, 90));
    });

    test('decisions stay the same after a restart at any fix', () {
      List<LocationSample> scenario() => <LocationSample>[
            ...walk(0, 90, fromEast: 0, speed: 0.8),
            for (var second = 450; second < 900; second += 5)
              _fix(second,
                  east: 356 + 3 * math.sin(second / 40),
                  speed: 0.15,
                  speedAccuracy: 0.4,
                  activity: refused),
            ...walk(900, 60, fromEast: 356, speed: 1.3),
          ];
      final straight = _recorder();
      scenario().forEach(straight.add);
      for (final every in const <int>[1, 7]) {
        final restarted = _recorder(every);
        scenario().forEach(restarted.add);
        expect(_decisions(restarted), _decisions(straight));
        expect(restarted.stops.length, straight.stops.length);
      }
    });
  });
}

/// Fixes that stay [east] metres off while the phone does not move.
void _errorsAt(
  RouteRecorder route, {
  required double east,
  required int from,
  required int until,
}) {
  for (var second = from; second <= until; second += 15) {
    route.add(_fix(
      second,
      east: east + (second.isEven ? 3 : -3),
      accuracy: 9,
      speed: 0,
      speedAccuracy: 2.7,
      activity: _still(second),
    ));
  }
}
