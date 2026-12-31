import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// GPS errors around a stop, over many random seeds: bursts of wrong fixes
// indoors and long runs of poor fixes on the way out must neither end the
// stop, split the route nor make a stop up. Before the rules told them apart,
// a burst ended up to 46 % of the stops and added up to 560 m, and one ride
// in four was split at its first good fix. Generated coordinates only.

LocationSample _fix(
  num second,
  Place at, {
  required double accuracy,
  required double speed,
  required double speedAccuracy,
  required ActivitySnapshot? activity,
  List<ActivitySnapshot> readings = const <ActivitySnapshot>[],
}) {
  final time = _at(second);
  return LocationSample(
    latitude: latitudeOf(at.north),
    longitude: longitudeOf(at.east),
    capturedAt: time,
    horizontalAccuracy: accuracy,
    verticalAccuracy: 3,
    speed: speed,
    speedAccuracy: speedAccuracy,
    provider: 'fused',
    trackId: 'track',
    capturedActivity: activity,
    activityReadings: readings,
    nativeReceivedAt: time.add(const Duration(milliseconds: 200)),
    captureGenerationId: 'generation',
    monotonicDomainId: 'boot',
    nativeLifecycle: TrackerLifecycle.tracking,
    samplingProfile: SamplingProfile.moving,
    mockDetectionAvailable: true,
  );
}

DateTime _at(num second) =>
    simulatedStart.add(Duration(milliseconds: (second * 1000).round()));

ActivitySnapshot _reading(TrackingActivityType type, num second, int percent) =>
    ActivitySnapshot(
      type: type,
      confidence: percent,
      recordedAt: _at(second),
      source: 'android_activity_recognition',
    );

final ActivitySnapshot _refused = SimulatedPhone.refusedReading(simulatedStart);

/// A walk to the place, then a stop there until [until] with a fix a minute.
RouteRecorder _stopped({int until = 1200, required bool permission}) {
  final route = RouteRecorder(startedAt: simulatedStart);
  for (var second = 0; second <= 48; second += 6) {
    route.add(_fix(
      second,
      (east: -60 + second * 1.25, north: 0),
      accuracy: 5,
      speed: 1.25,
      speedAccuracy: 0.2,
      activity: permission
          ? _reading(TrackingActivityType.walking, second, 95)
          : _refused,
    ));
  }
  for (var second = 60; second <= until; second += 60) {
    route.add(_fix(
      second,
      (east: second % 3 - 1.0, north: second % 2 * 1.0),
      accuracy: 5,
      speed: 0.05,
      speedAccuracy: 0.3,
      activity: permission
          ? _reading(TrackingActivityType.stationary, second, 100)
          : _refused,
    ));
  }
  expect(route.openStop, isNotNull);
  return route;
}

void main() {
  for (final permission in const <bool>[true, false]) {
    final who = permission ? 'with readings' : 'without the permission';

    // Twelve fixes over a minute, 35 to 100 m off and wandering about the
    // place, after an hour and a half without any; then the phone is seen at
    // the place again.
    for (final (name, from, to, speed)
        in const <(String, double, double, double)>[
      ('unusable', 3, 14, 0),
      ('poor', 2, 6, 0.3),
      ('fair', 1.6, 3, 0.3),
    ]) {
      test('indoor bursts with a $name Doppler speed end no stop, $who', () {
        const seeds = 400;
        var ended = 0;
        for (var seed = 0; seed < seeds; seed += 1) {
          final random = math.Random(seed);
          final route = _stopped(permission: permission);
          final before = route.distanceMeters;
          var bearing = random.nextDouble() * 2 * math.pi;
          for (var i = 1; i <= 12; i += 1) {
            bearing += (random.nextDouble() - 0.5) * 1.2;
            final off = 35 + random.nextDouble() * 65;
            route.add(_fix(
              6600 + i * 5,
              (east: off * math.sin(bearing), north: off * math.cos(bearing)),
              accuracy: 8 + random.nextDouble() * 6,
              speed: speed,
              speedAccuracy: from + random.nextDouble() * (to - from),
              activity: permission
                  ? _reading(TrackingActivityType.stationary, 1200, 100)
                  : _refused,
            ));
          }
          for (var i = 0; i < 20; i += 1) {
            route.add(_fix(
              6670 + i * 8,
              (east: gaussian(random) * 8, north: gaussian(random) * 8),
              accuracy: 6,
              speed: 0,
              speedAccuracy: 3,
              activity: permission
                  ? _reading(TrackingActivityType.unknown, 6668 + i * 8, 40)
                  : _refused,
            ));
          }
          expect(route.splits, isEmpty, reason: 'burst $seed split the route');
          if (route.openStop == null || route.stops.length != 1) {
            ended += 1;
          } else {
            expect(route.distanceMeters, before, reason: 'burst $seed');
          }
        }
        expect(ended / seeds, lessThanOrEqualTo(.01));
      });
    }

    // Leaving a stop on a ride whose first minutes give only poor fixes.
    test('poor fixes on the way out split no route, $who', () {
      const minutes = <int>[1, 2, 3, 5, 8, 12, 15];
      for (var seed = 0; seed < 280; seed += 1) {
        final random = math.Random(seed);
        final poorSeconds = minutes[seed % minutes.length] * 60;
        final speed = 4 + random.nextDouble() * 12;
        final route = _stopped(permission: permission);
        final before = route.distanceMeters;
        const left = 1205;
        var travelled = 0.0;
        for (var second = 5; second <= poorSeconds + 120; second += 5) {
          final poor = second <= poorSeconds;
          travelled = speed * second;
          final sigma = poor ? 20.0 : 3.0;
          route.add(_fix(
            left + second,
            (
              east: travelled + gaussian(random) * sigma,
              north: gaussian(random) * sigma,
            ),
            accuracy: poor ? 25 + random.nextDouble() * 60 : 4,
            speed: speed + gaussian(random),
            speedAccuracy: poor ? 2 + random.nextDouble() * 4 : 0.5,
            activity: permission
                ? _reading(TrackingActivityType.inVehicle, left + second, 95)
                : _refused,
          ));
        }
        final trip = 'trip $seed, poor for $poorSeconds s';
        expect(route.splits, isEmpty, reason: trip);
        expect(route.stops, hasLength(1), reason: trip);
        // One straight line replaces the poor fixes, on a straight road.
        expect(
          (route.distanceMeters - before) / travelled,
          closeTo(1, .02),
          reason: trip,
        );
        expect(
          secondsOf(route.stops.single.endedAt!),
          inInclusiveRange(left - 5, left + 30),
          reason: trip,
        );
      }
    });

    // Leaving a long stop, where the satellites are off: for a minute or two
    // the phone knows its position only from cell towers, to within several
    // hundred metres. Such a fix lies "within its accuracy" of the place for
    // kilometres, so it must not say that the phone is still there.
    test('cell-tower fixes on the way out do not keep the stop, $who', () {
      for (var seed = 0; seed < 200; seed += 1) {
        final random = math.Random(seed);
        final speed = seed.isEven ? 1.4 : 6 + random.nextDouble() * 10;
        final riding = speed > 3;
        final moving = riding
            ? TrackingActivityType.inVehicle
            : TrackingActivityType.walking;
        final route = _stopped(permission: permission);
        const left = 1205;
        // One to three positions from cell towers, a minute apart.
        final coarse = 1 + seed % 3;
        for (var i = 1; i <= coarse; i += 1) {
          final second = left + i * 60;
          final accuracy = 400 + random.nextDouble() * 800;
          route.add(_fix(
            second,
            (
              east: speed * i * 60 + gaussian(random) * accuracy / 3,
              north: gaussian(random) * accuracy / 3,
            ),
            accuracy: accuracy,
            speed: 0,
            speedAccuracy: 0,
            activity: permission ? _reading(moving, second - 20, 95) : _refused,
            readings: permission
                ? <ActivitySnapshot>[
                    for (var at = second - 50; at < second; at += 15)
                      _reading(moving, at, 95),
                  ]
                : const <ActivitySnapshot>[],
          ));
        }
        final awake = left + coarse * 60 + 10;
        for (var second = awake; second <= awake + 120; second += 5) {
          route.add(_fix(
            second,
            (
              east: speed * (second - left) + gaussian(random) * 3,
              north: gaussian(random) * 3,
            ),
            accuracy: 4,
            speed: speed + gaussian(random) * 0.2,
            speedAccuracy: 0.4,
            activity: permission ? _reading(moving, second, 95) : _refused,
          ));
        }
        final trip = 'trip $seed, $coarse cell fixes, ${speed.round()} m/s';
        expect(route.splits, isEmpty, reason: trip);
        expect(route.stops, hasLength(1), reason: trip);
        // By the last fix at the place, or by the first reading that said
        // moving. After one minute on foot the first good fix says it, as it
        // would without the fix from the cell towers.
        expect(
          secondsOf(route.stops.single.endedAt!),
          lessThanOrEqualTo(coarse == 1 && !riding ? awake : left + 15),
          reason: trip,
        );
      }
    });

    // The phone rides away while it is silent for forty minutes.
    test('a stop left during an outage ends when it was left, $who', () {
      for (final speedAccuracy in const <double>[0.4, 1.84, 2.5]) {
        final route = _stopped(permission: permission);
        for (var i = 0; i < 24; i += 1) {
          route.add(_fix(
            3600 + i * 5,
            (east: 28000 + i * 60.0, north: 0),
            accuracy: 4,
            speed: 12,
            speedAccuracy: speedAccuracy,
            activity: permission
                ? _reading(TrackingActivityType.inVehicle, 3600 + i * 5, 95)
                : _refused,
            readings: permission && i == 0
                ? <ActivitySnapshot>[
                    _reading(TrackingActivityType.stationary, 1230, 100),
                    for (var second = 1290; second < 3600; second += 45)
                      _reading(TrackingActivityType.inVehicle, second, 95),
                  ]
                : const <ActivitySnapshot>[],
          ));
        }
        final phone = 'speed ± $speedAccuracy m/s';
        expect(route.splits, isEmpty, reason: phone);
        expect(route.visibleGaps, 1, reason: phone);
        // By the first of the moving readings, or by the last fix at the
        // place where there are none.
        expect(
          secondsOf(route.stops.single.endedAt!),
          permission ? 1290 : 1200,
          reason: phone,
        );
      }
    });
  }

  for (final phone in _misreporting) {
    test(
        'a phone that misreports during ${phone.seconds ~/ 60} minutes after '
        '${phone.how}, ${phone.who}', () {
      final riding = phone.speed > 3;
      final length = phone.speed * 600;
      var found = 0;
      final added = <double>[];
      for (var seed = 1; seed <= 200; seed += 1) {
        final trip = SimulatedTrip(
          seed,
          length: length,
          speed: phone.speed,
          shortestLeg: riding ? 60 : 40,
          longestLeg: riding ? 300 : 140,
          waits: <SimulatedWait>[
            (atMeters: length / 2, seconds: phone.seconds),
          ],
        );
        final route = SimulatedRecording.of(
          trip,
          SimulatedPhone(
            vehicle: riding,
            speedAccuracy: seed % 4 < 2 ? 0.4 : 1.8,
            evidence: phone.evidence,
            waitNoise: 6,
            stopSampling: phone.sampling,
            misreports: true,
          ),
          seed,
        ).route;
        expect(route.splits, isEmpty, reason: 'trip $seed was split');
        if (route.stops.length == 1) found += 1;
        added.add(route.distanceMeters - trip.length);
      }
      expect(
        found,
        greaterThanOrEqualTo(phone.found),
        reason: 'trips of 200 with their one stop',
      );
      expect(
        quantile(added, .95),
        lessThanOrEqualTo(phone.addedMeters),
        reason: 'metres the stop adds to 19 trips in 20',
      );
    });
  }
}

// A phone that knows less than it says while it lies still: its position
// wanders 30 to 80 m from the place within minutes, it calls that 3 to 5
// times more accurate than it is, and its speed follows the wandering. To the
// rules that is somebody walking about slowly, so they lose stops and count
// the wandering as distance. No route is split.
//
// A weakness, written down so that it can only get better: of 200 trips at
// least [found] show their one stop, and 19 in 20 gain at most [addedMeters].
// A number in [found] may only rise, one in [addedMeters] only fall.
const _misreporting = <({
  String how,
  double speed,
  int seconds,
  String who,
  SimulatedEvidence evidence,
  SimulatedStopSampling sampling,
  int found,
  int addedMeters,
})>[
  (
    how: 'a ride',
    speed: 8,
    seconds: 420,
    who: 'with readings',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.steady,
    found: 178,
    addedMeters: 83
  ),
  (
    how: 'a ride',
    speed: 8,
    seconds: 1200,
    who: 'with readings',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.steady,
    found: 190,
    addedMeters: 312
  ),
  (
    how: 'a walk',
    speed: 1.3,
    seconds: 420,
    who: 'with readings',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.steady,
    found: 180,
    addedMeters: 137
  ),
  (
    how: 'a walk',
    speed: 1.3,
    seconds: 1200,
    who: 'with readings',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.steady,
    found: 186,
    addedMeters: 366
  ),
  (
    how: 'a ride',
    speed: 8,
    seconds: 420,
    who: 'as Android samples a stop',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.android,
    found: 137,
    addedMeters: 120
  ),
  (
    how: 'a ride',
    speed: 8,
    seconds: 1200,
    who: 'as Android samples a stop',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.android,
    found: 187,
    addedMeters: 335
  ),
  (
    how: 'a walk',
    speed: 1.3,
    seconds: 420,
    who: 'as Android samples a stop',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.android,
    found: 157,
    addedMeters: 153
  ),
  (
    how: 'a walk',
    speed: 1.3,
    seconds: 1200,
    who: 'as Android samples a stop',
    evidence: SimulatedEvidence.readings,
    sampling: SimulatedStopSampling.android,
    found: 182,
    addedMeters: 400
  ),
  (
    how: 'a ride',
    speed: 8,
    seconds: 420,
    who: 'without the permission',
    evidence: SimulatedEvidence.refused,
    sampling: SimulatedStopSampling.steady,
    found: 65,
    addedMeters: 198
  ),
  (
    how: 'a ride',
    speed: 8,
    seconds: 1200,
    who: 'without the permission',
    evidence: SimulatedEvidence.refused,
    sampling: SimulatedStopSampling.steady,
    found: 114,
    addedMeters: 603
  ),
  (
    how: 'a walk',
    speed: 1.3,
    seconds: 420,
    who: 'without the permission',
    evidence: SimulatedEvidence.refused,
    sampling: SimulatedStopSampling.steady,
    found: 63,
    addedMeters: 267
  ),
  (
    how: 'a walk',
    speed: 1.3,
    seconds: 1200,
    who: 'without the permission',
    evidence: SimulatedEvidence.refused,
    sampling: SimulatedStopSampling.steady,
    found: 123,
    addedMeters: 644
  ),
];
