import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// Two hundred random stops of 7 and 20 minutes for every way of moving, kind
// of reception indoors and with or without activity readings: each is found
// once, on time, and nothing else is. Generated coordinates only.
//
// The fixes drift by 6 m indoors. Known to be missed: without the permission
// and with a Doppler speed of ± 1.8 m/s or worse, drift of 8 to 10 m looks
// like movement for minutes, and up to 1 in 20 stops of 7 minutes is lost.

const _stops = 200;

/// Seconds a stop may start and end off the true time: at 0.8 m/s it takes 80
/// seconds alone to get where the phone can't be at the place any more.
const _startLimit = 60;
int _endLimit(double speed) => speed < 1 ? 150 : 75;

/// Share of the stops that must be on time; the others are seconds later.
const _onTime = .95;

/// Nothing may be further off than this.
const _worst = 150;

void main() {
  for (final (how, speed) in const <(String, double)>[
    ('a ride', 8),
    ('a walk', 1.3),
    ('a slow walk', 0.8),
  ]) {
    for (final reception in SimulatedReception.values) {
      for (final (who, evidence) in const <(String, SimulatedEvidence)>[
        ('with readings', SimulatedEvidence.readings),
        ('without the permission', SimulatedEvidence.refused),
      ]) {
        test('stops on $how with ${reception.name} reception are found, $who',
            () => _check(speed, reception, evidence));
      }
    }
  }
}

void _check(
  double speed,
  SimulatedReception reception,
  SimulatedEvidence evidence,
) {
  final riding = speed > 3;
  final length = speed * 600;
  var startsOnTime = 0;
  var endsOnTime = 0;
  for (var seed = 1; seed <= _stops; seed += 1) {
    final trip = SimulatedTrip(
      seed,
      length: length,
      speed: speed,
      shortestLeg: riding ? 60 : 40,
      longestLeg: riding ? 300 : 140,
      waits: <SimulatedWait>[
        (atMeters: length / 2, seconds: seed.isOdd ? 420 : 1200),
      ],
    );
    final phone = SimulatedPhone(
      vehicle: riding,
      // Half of the phones measure speed too poorly to show a walk.
      speedAccuracy: seed % 4 < 2 ? 0.4 : 1.8,
      evidence: evidence,
      reception: reception,
      waitNoise: 6,
    );
    final route = SimulatedRecording.of(trip, phone, seed).route;
    final wait = trip.waits.single;
    expect(
      route.stops,
      hasLength(1),
      reason: 'trip $seed waits once, for ${wait.seconds} s',
    );
    expect(route.splits, isEmpty, reason: 'trip $seed was split');
    final stop = route.stops.single;
    final start = secondsOf(stop.startedAt) - wait.from;
    final end = secondsOf(stop.endedAt!) - wait.from - wait.seconds;
    expect(start.abs(), lessThan(_worst), reason: 'start of trip $seed');
    expect(end.abs(), lessThan(_worst), reason: 'end of trip $seed');
    if (start.abs() <= _startLimit) startsOnTime += 1;
    if (end.abs() <= _endLimit(speed)) endsOnTime += 1;
  }
  expect(startsOnTime / _stops, greaterThanOrEqualTo(_onTime));
  expect(endsOnTime / _stops, greaterThanOrEqualTo(_onTime));
}
