import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// Two hundred random stops of 7 and 20 minutes for every way of moving, kind
// of reception indoors and with or without activity readings: each is found
// once, on time, and nothing else is. First with a fix every 20 s at the
// stop, then as an Android phone samples one. Generated coordinates only.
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

// As an Android phone samples a stop of a High or Precised route
// ([SimulatedStopSampling.android]), with readings; without them a phone
// never takes up a stop's rate. Each stop is found once and nothing is split,
// as above. When its end is known is another matter: the phone reports a fix
// only 10 m from the last one, and from minute 10 on none from satellites, so
// the end is the first fix after it has woken up.
//
// Of 200 stops each, so many end within 60 s of the true time, the mark of
// the field tests. Measured, not wished for: a number here may only rise.
const _androidStops = <({
  String how,
  double speed,
  SimulatedReception reception,
  int seconds,
  int withinAMinute,
})>[
  (
    how: 'a ride',
    speed: 8,
    reception: SimulatedReception.good,
    seconds: 420,
    withinAMinute: 200
  ),
  (
    how: 'a ride',
    speed: 8,
    reception: SimulatedReception.good,
    seconds: 1200,
    withinAMinute: 163
  ),
  (
    how: 'a ride',
    speed: 8,
    reception: SimulatedReception.poor,
    seconds: 420,
    withinAMinute: 200
  ),
  (
    how: 'a ride',
    speed: 8,
    reception: SimulatedReception.poor,
    seconds: 1200,
    withinAMinute: 200
  ),
  (
    how: 'a ride',
    speed: 8,
    reception: SimulatedReception.silent,
    seconds: 420,
    withinAMinute: 200
  ),
  (
    how: 'a ride',
    speed: 8,
    reception: SimulatedReception.silent,
    seconds: 1200,
    withinAMinute: 130
  ),
  (
    how: 'a walk',
    speed: 1.3,
    reception: SimulatedReception.good,
    seconds: 420,
    withinAMinute: 187
  ),
  (
    how: 'a walk',
    speed: 1.3,
    reception: SimulatedReception.good,
    seconds: 1200,
    withinAMinute: 148
  ),
  (
    how: 'a walk',
    speed: 1.3,
    reception: SimulatedReception.poor,
    seconds: 420,
    withinAMinute: 178
  ),
  (
    how: 'a walk',
    speed: 1.3,
    reception: SimulatedReception.poor,
    seconds: 1200,
    withinAMinute: 179
  ),
  (
    how: 'a walk',
    speed: 1.3,
    reception: SimulatedReception.silent,
    seconds: 420,
    withinAMinute: 170
  ),
  (
    how: 'a walk',
    speed: 1.3,
    reception: SimulatedReception.silent,
    seconds: 1200,
    withinAMinute: 110
  ),
  (
    how: 'a slow walk',
    speed: 0.8,
    reception: SimulatedReception.good,
    seconds: 420,
    withinAMinute: 92
  ),
  (
    how: 'a slow walk',
    speed: 0.8,
    reception: SimulatedReception.good,
    seconds: 1200,
    withinAMinute: 86
  ),
  (
    how: 'a slow walk',
    speed: 0.8,
    reception: SimulatedReception.poor,
    seconds: 420,
    withinAMinute: 57
  ),
  (
    how: 'a slow walk',
    speed: 0.8,
    reception: SimulatedReception.poor,
    seconds: 1200,
    withinAMinute: 71
  ),
  (
    how: 'a slow walk',
    speed: 0.8,
    reception: SimulatedReception.silent,
    seconds: 420,
    withinAMinute: 68
  ),
  (
    how: 'a slow walk',
    speed: 0.8,
    reception: SimulatedReception.silent,
    seconds: 1200,
    withinAMinute: 75
  ),
];

/// No end of such a stop may be further off than this.
const _androidWorst = 160;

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

  for (final stop in _androidStops) {
    test(
        'stops of ${stop.seconds ~/ 60} minutes on ${stop.how} with '
        '${stop.reception.name} reception are found as Android samples them',
        () => _checkAndroid(
              stop.speed,
              stop.reception,
              stop.seconds,
              withinAMinute: stop.withinAMinute,
            ));
  }

  // A day that ends at a stop. Android sends nothing while the phone lies
  // still, so before a pause or stop ends the capture the package asks for
  // one more fix: as good as the place allows, from cell towers where nothing
  // else gets through. With it the stop lasts until the day ends. Known to be
  // missed: 1 stop in 200 that began without reception, and every such stop
  // on a phone that gets no position at all at the end.
  for (final (how, speed) in const <(String, double)>[
    ('a ride', 8),
    ('a walk', 1.3),
  ]) {
    for (final reception in SimulatedReception.values) {
      test(
          'the last stop of a day after $how lasts until the day ends, with '
          '${reception.name} reception',
          () => _checkLastStop(speed, reception));
    }
  }
}

void _checkAndroid(
  double speed,
  SimulatedReception reception,
  int seconds, {
  required int withinAMinute,
}) {
  final riding = speed > 3;
  final length = speed * 600;
  var startsOnTime = 0;
  var endsWithinAMinute = 0;
  for (var seed = 1; seed <= _stops; seed += 1) {
    final trip = SimulatedTrip(
      seed,
      length: length,
      speed: speed,
      shortestLeg: riding ? 60 : 40,
      longestLeg: riding ? 300 : 140,
      waits: <SimulatedWait>[(atMeters: length / 2, seconds: seconds)],
    );
    final phone = SimulatedPhone(
      vehicle: riding,
      speedAccuracy: seed % 4 < 2 ? 0.4 : 1.8,
      reception: reception,
      waitNoise: 6,
      stopSampling: SimulatedStopSampling.android,
    );
    final route = SimulatedRecording.of(trip, phone, seed).route;
    final wait = trip.waits.single;
    expect(route.stops, hasLength(1), reason: 'trip $seed waits once');
    expect(route.splits, isEmpty, reason: 'trip $seed was split');
    final stop = route.stops.single;
    final start = secondsOf(stop.startedAt) - wait.from;
    final end = secondsOf(stop.endedAt!) - wait.from - wait.seconds;
    expect(start.abs(), lessThan(_worst), reason: 'start of trip $seed');
    expect(end.abs(), lessThan(_androidWorst), reason: 'end of trip $seed');
    if (start.abs() <= _startLimit) startsOnTime += 1;
    if (end.abs() <= 60) endsWithinAMinute += 1;
  }
  expect(startsOnTime / _stops, greaterThanOrEqualTo(_onTime));
  expect(
    endsWithinAMinute,
    greaterThanOrEqualTo(withinAMinute),
    reason: 'stops of $_stops that end within 60 s',
  );
}

void _checkLastStop(double speed, SimulatedReception reception) {
  final riding = speed > 3;
  final length = speed * 300;
  for (final seconds in const <int>[420, 1200, 2400]) {
    var found = 0;
    var startsOnTime = 0;
    for (var seed = 1; seed <= _stops; seed += 1) {
      final trip = SimulatedTrip(
        seed,
        length: length,
        speed: speed,
        shortestLeg: riding ? 60 : 40,
        longestLeg: riding ? 300 : 140,
        waits: <SimulatedWait>[(atMeters: length, seconds: seconds)],
      );
      final phone = SimulatedPhone(
        vehicle: riding,
        speedAccuracy: seed % 4 < 2 ? 0.4 : 1.8,
        reception: reception,
        waitNoise: 6,
        stopSampling: SimulatedStopSampling.android,
      );
      final route = SimulatedRecording.of(trip, phone, seed).route;
      final day = 'day $seed with $seconds s at the last stop';
      expect(route.splits, isEmpty, reason: day);
      expect(route.stops.length, lessThanOrEqualTo(1), reason: day);
      if (route.stops.isEmpty) continue;
      found += 1;
      final wait = trip.waits.single;
      final stop = route.stops.single;
      final start = secondsOf(stop.startedAt) - wait.from;
      if (start.abs() <= _startLimit) startsOnTime += 1;
      expect(
        wait.from + wait.seconds - secondsOf(stop.endedAt!),
        // A fix is stamped up to 0.3 s after its second.
        inInclusiveRange(-1, 15),
        reason: 'seconds the stop ends before $day does',
      );
    }
    expect(
      found,
      reception == SimulatedReception.silent ? greaterThanOrEqualTo(199) : 200,
      reason: 'last stops of $seconds s found',
    );
    expect(startsOnTime / _stops, greaterThanOrEqualTo(_onTime));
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
