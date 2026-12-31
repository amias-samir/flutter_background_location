import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/domain/doppler_distance.dart';
import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// How close a recorded walk or ride comes to the way really travelled, over
// sixty random trips per case. Generated coordinates only.
//
// The limits, for every case:
// - no stop is made up, no route is split, and a walk keeps its fixes;
// - 95 % of the way lies within 10 m of the recorded line, and the worst
//   place of a typical trip within 25 m;
// - the distance by Doppler speeds (`DopplerDistance`) is within 3 % in half
//   of the trips and within 5 % in nine of ten.
//
// The measured distance, straight lines between fixes that are each some
// metres off, can't meet that on a walk: `measured` holds what it reaches.
// Where the Doppler distance can't either, `reaches` says how far it gets.
// Such a case fails when it gets worse, and also once it meets the limit, so
// that the note goes.

/// Percent of the true distance: the median trip and nine of ten.
typedef _Error = (double median, double most);

typedef _Case = ({
  String name,
  double speed,
  int pauses,
  SimulatedPhone phone,
  double kept,
  _Error measured,
  _Error? reaches,
});

const _refused = SimulatedEvidence.refused;
const _none = SimulatedEvidence.none;
const _limit = (3.0, 5.0);
const _trips = 60;

const _walks = <_Case>[
  (
    name: 'a walk with 2 m of GPS error',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(noise: 2),
    kept: .95,
    measured: (0.5, 1.5),
    reaches: null,
  ),
  (
    name: 'a walk with 3 m',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(),
    kept: .95,
    measured: (2.5, 3.5),
    reaches: null,
  ),
  (
    name: 'a walk with 5 m',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(noise: 5),
    kept: .95,
    measured: (9, 11),
    reaches: null,
  ),
  (
    name: 'a walk with four pauses',
    speed: 1.3,
    pauses: 4,
    phone: SimulatedPhone(),
    kept: .70,
    measured: (3, 4),
    reaches: null,
  ),
  (
    name: 'a walk without the permission',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(evidence: _refused),
    kept: .99,
    measured: (3, 4),
    reaches: null,
  ),
  (
    name: 'a walk with four pauses, without the permission',
    speed: 1.3,
    pauses: 4,
    phone: SimulatedPhone(evidence: _refused),
    kept: .70,
    measured: (2.5, 4),
    reaches: null,
  ),
  (
    name: 'a walk with an iPhone, without the permission',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(evidence: _none),
    kept: .99,
    measured: (3, 4),
    reaches: null,
  ),
  (
    name: 'a walk at the Precised preset',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(intervalSeconds: 3, waitIntervalSeconds: 15),
    kept: .95,
    measured: (5.5, 6.5),
    reaches: null,
  ),
  (
    name: 'a walk whose Doppler speed reads 3 % high',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(speedBias: 1.03),
    kept: .95,
    measured: (2.5, 3.5),
    reaches: null,
  ),
  (
    name: 'a walk with a Doppler speed of ± 1.1 m/s',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(speedAccuracy: 1.1),
    kept: .95,
    measured: (2.5, 3.5),
    reaches: null,
  ),
  (
    name: 'a walk with a Doppler speed of ± 1.8 m/s',
    speed: 1.3,
    pauses: 0,
    phone: SimulatedPhone(speedAccuracy: 1.8),
    kept: .95,
    measured: (2.5, 3.5),
    reaches: null,
  ),
  (
    // Straight lines, and the drift of the pauses before they are noticed.
    name: 'a walk with four pauses and a Doppler speed of ± 1.1 m/s',
    speed: 1.3,
    pauses: 4,
    phone: SimulatedPhone(speedAccuracy: 1.1),
    kept: .70,
    measured: (4.5, 7),
    reaches: (4.5, 7),
  ),
  (
    name: 'a slow walk',
    speed: 0.8,
    pauses: 0,
    phone: SimulatedPhone(),
    kept: .90,
    measured: (8.5, 10),
    reaches: null,
  ),
  (
    name: 'a slow walk without the permission',
    speed: 0.8,
    pauses: 0,
    phone: SimulatedPhone(evidence: _refused),
    kept: .95,
    measured: (9, 10.5),
    reaches: null,
  ),
  (
    name: 'a slow walk with four pauses, without the permission',
    speed: 0.8,
    pauses: 4,
    phone: SimulatedPhone(evidence: _refused),
    kept: .65,
    measured: (7, 9),
    reaches: null,
  ),
  (
    // Three legs in ten have a Doppler speed too imprecise to count by.
    name: 'a slow walk with 5 m',
    speed: 0.8,
    pauses: 0,
    phone: SimulatedPhone(noise: 5),
    kept: .85,
    measured: (24.5, 28),
    reaches: (7.5, 9),
  ),
  (
    name: 'a slow walk with 5 m, without the permission',
    speed: 0.8,
    pauses: 0,
    phone: SimulatedPhone(noise: 5, evidence: _refused),
    kept: .90,
    measured: (25.5, 29),
    reaches: (7.5, 10.5),
  ),
  (
    // No Doppler speed is good enough at this pace: straight lines only.
    name: 'a slow walk with a Doppler speed of ± 1.1 m/s',
    speed: 0.8,
    pauses: 0,
    phone: SimulatedPhone(speedAccuracy: 1.1),
    kept: .90,
    measured: (8.5, 10),
    reaches: (8.5, 10),
  ),
  (
    name: 'a slow walk with a Doppler speed of ± 1.1 m/s, without the '
        'permission',
    speed: 0.8,
    pauses: 0,
    phone: SimulatedPhone(speedAccuracy: 1.1, evidence: _refused),
    kept: .90,
    measured: (9, 10),
    reaches: (9, 10),
  ),
];

const _rides = <_Case>[
  (
    name: 'a winding ride',
    speed: 7,
    pauses: 0,
    phone: SimulatedPhone(vehicle: true),
    kept: .99,
    measured: (1.5, 2),
    reaches: null,
  ),
  (
    name: 'a winding ride without the permission',
    speed: 7,
    pauses: 0,
    phone: SimulatedPhone(vehicle: true, evidence: _refused),
    kept: .99,
    measured: (1.5, 2),
    reaches: null,
  ),
  (
    name: 'a winding ride with a Doppler speed of ± 1.8 m/s',
    speed: 7,
    pauses: 0,
    phone: SimulatedPhone(vehicle: true, speedAccuracy: 1.8),
    kept: .99,
    measured: (1.5, 2),
    reaches: null,
  ),
  (
    name: 'a drive',
    speed: 14,
    pauses: 0,
    phone: SimulatedPhone(vehicle: true),
    kept: .99,
    measured: (2, 2.5),
    reaches: null,
  ),
];

void main() {
  for (final scenario in <_Case>[..._walks, ..._rides]) {
    test(scenario.name, () => _check(scenario));
  }
}

void _check(_Case scenario) {
  final riding = scenario.speed > 3;
  final length = switch (scenario.speed) {
    < 1 => 1200.0,
    < 3 => 1500.0,
    < 10 => 5000.0,
    _ => 10000.0,
  };
  final measured = <double>[];
  final doppler = <double>[];
  final kept = <double>[];
  final worst = <double>[];
  final path = <double>[];
  for (var seed = 1; seed <= _trips; seed += 1) {
    final random = math.Random(seed * 31 + 5);
    final trip = SimulatedTrip(
      seed,
      length: length,
      speed: scenario.speed,
      shortestLeg: riding ? 60 : 40,
      longestLeg: riding ? 220 : 140,
      waits: <SimulatedWait>[
        for (var index = 1; index <= scenario.pauses; index += 1)
          (
            atMeters: length * index / (scenario.pauses + 1),
            seconds: 40 + random.nextInt(51),
          ),
      ],
    );
    final recording = SimulatedRecording.of(
      trip,
      scenario.phone,
      seed,
      config: scenario.phone.intervalSeconds == 3
          ? const TrackingConfig(accuracy: TrackingAccuracy.precised)
          : const TrackingConfig(),
    );
    final route = recording.route;
    expect(route.stops, isEmpty, reason: 'trip $seed made a stop up');
    expect(route.splits, isEmpty, reason: 'trip $seed was split');
    measured.add(recording.measuredErrorPercent);
    doppler.add(
      100 * (DopplerDistance.ofRoute(route.points).meters / trip.length - 1),
    );
    kept.add(route.accepted.length / route.points.length);
    final errors = recording.pathErrors();
    path.addAll(errors);
    worst.add(errors.reduce(math.max));
  }

  expect(median(kept), greaterThanOrEqualTo(scenario.kept));
  expect(
    path.where((meters) => meters <= 10).length / path.length,
    greaterThanOrEqualTo(.95),
    reason: 'of the way lies within 10 m of the recorded line',
  );
  expect(median(worst), lessThanOrEqualTo(25));

  _expectWithin(measured, scenario.measured, 'measured distance');
  final reaches = scenario.reaches;
  _expectWithin(doppler, reaches ?? _limit, 'distance by Doppler speeds');
  if (reaches != null) {
    expect(
      _within(doppler, _limit),
      isFalse,
      reason: 'the distance by Doppler speeds meets the limit now: '
          'remove its exception',
    );
  }
}

_Error _of(List<double> errors) =>
    (median(errors).abs(), quantile(errors.map((e) => e.abs()), .9));

bool _within(List<double> errors, _Error limit) {
  final (middle, most) = _of(errors);
  return middle <= limit.$1 && most <= limit.$2;
}

void _expectWithin(List<double> errors, _Error limit, String what) {
  final (middle, most) = _of(errors);
  expect(
    _within(errors, limit),
    isTrue,
    reason: 'the $what is ${middle.toStringAsFixed(1)} % off in the median '
        'and ${most.toStringAsFixed(1)} % in nine of ten trips, more than '
        '${limit.$1} and ${limit.$2} %',
  );
}
