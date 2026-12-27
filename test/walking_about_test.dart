import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// A stay at a place where the phone's owner keeps walking about: a shop, a
// kitchen, a garden. The readings then show walking all the time, so only the
// fixes show that the route gets nowhere. Generated coordinates only.

const _pace = 1.25;

/// Seconds the way to the place and the way on take.
const _way = 240;

LocationSample _fix(
  int second,
  Place at, {
  required double speed,
  required ActivitySnapshot activity,
  required List<ActivitySnapshot> readings,
}) {
  final capturedAt = simulatedStart.add(Duration(seconds: second));
  return LocationSample(
    latitude: latitudeOf(at.north),
    longitude: longitudeOf(at.east),
    capturedAt: capturedAt,
    horizontalAccuracy: 5,
    verticalAccuracy: 3,
    speed: speed,
    speedAccuracy: 0.4,
    provider: 'fused',
    trackId: 'track',
    capturedActivity: activity,
    activityReadings: readings,
    nativeReceivedAt: capturedAt.add(const Duration(milliseconds: 200)),
    providerTimeDeltaMsAtReceipt: 200,
    captureGenerationId: 'generation',
    monotonicDomainId: 'boot',
    nativeLifecycle: TrackerLifecycle.tracking,
    samplingProfile: SamplingProfile.moving,
    mockDetectionAvailable: true,
  );
}

ActivitySnapshot _walking(int second, {required bool iPhone}) =>
    ActivitySnapshot(
      type: TrackingActivityType.walking,
      confidence: 100,
      recordedAt: simulatedStart.add(Duration(seconds: second)),
      source:
          iPhone ? 'ios_core_motion_activity' : 'android_activity_recognition',
    );

/// Where the owner of the phone is, second by second: on the way to the
/// place at 0, 0, then for [minutes] within [radius] metres of it, standing
/// for a share of the time, and on the way on.
List<({Place place, double speed})> _day(
  math.Random random, {
  required int minutes,
  required double radius,
  double standing = .5,
}) {
  final day = <({Place place, double speed})>[
    for (var second = 0; second < _way; second += 1)
      (place: (east: (second - _way) * _pace, north: 0.0), speed: _pace),
  ];
  var east = 0.0;
  var north = 0.0;
  var course = random.nextDouble() * 6;
  var walks = true;
  for (var second = 0; second < minutes * 60; second += 1) {
    if (second % 40 == 0) walks = random.nextDouble() >= standing;
    if (walks) {
      course += (random.nextDouble() - .5) * .6;
      final next = (
        east: east + .8 * math.sin(course),
        north: north + .8 * math.cos(course),
      );
      if (math.sqrt(next.east * next.east + next.north * next.north) < radius) {
        east = next.east;
        north = next.north;
      } else {
        course += math.pi;
      }
    }
    day.add((place: (east: east, north: north), speed: walks ? .8 : 0));
  }
  for (var second = 0; second < _way; second += 1) {
    day.add((place: (east: east + second * _pace, north: north), speed: _pace));
  }
  return day;
}

RouteRecorder _record(
  List<({Place place, double speed})> day,
  math.Random random, {
  required bool iPhone,
  int? restartEvery,
}) {
  final route =
      RouteRecorder(startedAt: simulatedStart, restartEvery: restartEvery);
  // An iPhone reports changes only, Android every ten seconds or so.
  var newest = _walking(0, iPhone: iPhone);
  var error = (east: gaussian(random) * 3, north: gaussian(random) * 3);
  for (var second = 0; second < day.length; second += 5) {
    final readings = <ActivitySnapshot>[
      if (second == 0) newest,
      if (!iPhone && second > 0 && second % 10 == 0)
        newest = _walking(second - 1, iPhone: iPhone),
    ];
    error = (
      east: error.east * .85 + 1.8 * gaussian(random),
      north: error.north * .85 + 1.8 * gaussian(random),
    );
    final now = day[second];
    route.add(_fix(
      second,
      (
        east: now.place.east + error.east,
        north: now.place.north + error.north,
      ),
      speed: (now.speed + .15 * gaussian(random)).abs(),
      activity: newest,
      readings: readings,
    ));
  }
  route.complete();
  return route;
}

String _decisions(RouteRecorder route) => route.points
    .map((point) => '${point.accepted}/${point.rejectionReason}')
    .join(',');

void main() {
  for (final (phone, iPhone) in const <(String, bool)>[
    ('an iPhone', true),
    ('an Android phone', false),
  ]) {
    test('walking about at a place is one stop on $phone', () {
      var onTime = 0;
      for (var seed = 0; seed < 200; seed += 1) {
        final random = math.Random(seed);
        final route = _record(
          _day(random, minutes: 12, radius: 12),
          random,
          iPhone: iPhone,
        );
        expect(route.stops, hasLength(1), reason: 'visit $seed');
        final stop = route.stops.single;
        final start = secondsOf(stop.startedAt) - _way;
        final end = secondsOf(stop.endedAt!) - _way - 12 * 60;
        expect(start.abs(), lessThan(120), reason: 'start of visit $seed');
        expect(end.abs(), lessThan(120), reason: 'end of visit $seed');
        if (start.abs() <= 60 && end.abs() <= 60) onTime += 1;
        expect(route.splits, isEmpty);
      }
      expect(onTime, greaterThanOrEqualTo(190));
    });

    test('four minutes of it are no stop on $phone', () {
      for (var seed = 0; seed < 50; seed += 1) {
        final random = math.Random(seed);
        final route = _record(
          _day(random, minutes: 4, radius: 12),
          random,
          iPhone: iPhone,
        );
        expect(route.stops, isEmpty, reason: 'visit $seed');
      }
    });

    test('decisions stay the same after a restart at any fix on $phone', () {
      for (var seed = 0; seed < 5; seed += 1) {
        RouteRecorder record([int? restartEvery]) {
          final random = math.Random(seed);
          return _record(
            // Someone who never stands still is there for minutes before any
            // fix is held.
            _day(random, minutes: 12, radius: 12, standing: seed * .1),
            random,
            iPhone: iPhone,
            restartEvery: restartEvery,
          );
        }

        final straight = record();
        for (final every in const <int>[1, 7]) {
          final restarted = record(every);
          expect(_decisions(restarted), _decisions(straight));
          expect(
            restarted.stops.map((stop) => (stop.startedAt, stop.endedAt)),
            straight.stops.map((stop) => (stop.startedAt, stop.endedAt)),
          );
        }
      }
    });

    test('a street walked up and down is no stop on $phone', () {
      for (final (speed, length) in const <(double, double)>[
        (1.2, 120),
        (0.9, 80),
      ]) {
        for (var seed = 0; seed < 20; seed += 1) {
          final route = _record(
            <({Place place, double speed})>[
              for (var second = 0; second < 1800; second += 1)
                (
                  place: (
                    east: (length - second * speed % (2 * length)).abs(),
                    north: 0.0,
                  ),
                  speed: speed,
                ),
            ],
            math.Random(seed),
            iPhone: iPhone,
          );
          expect(route.stops, isEmpty, reason: '$speed m/s, walk $seed');
        }
      }
    });
  }
}
