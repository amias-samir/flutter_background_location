import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker_advanced.dart';
import 'package:flutter_background_location_tracker/src/application/route_decision_engine.dart';
import 'package:flutter_background_location_tracker/src/domain/kinematic_policy.dart';
import 'package:flutter_background_location_tracker/src/domain/track_geodesy.dart';
import 'package:flutter_test/flutter_test.dart';

// Every scenario reproduces a failure mode of the 2026-10-24 two-phone field
// test with generated coordinates around a synthetic origin.

const _metersPerDegree = 111195.07973436875;
const _originLatitude = 0.5;
const _originLongitude = 0.5;
final _t0 = DateTime.utc(2026, 10, 24, 3);

double _lat(double north) => _originLatitude + north / _metersPerDegree;
double _lon(double east) =>
    _originLongitude +
    east / (_metersPerDegree * math.cos(_originLatitude * math.pi / 180));

ActivitySnapshot _reading(
  TrackingActivityType type,
  int confidence,
  DateTime at, {
  String source = 'android_activity_recognition',
}) =>
    ActivitySnapshot(
      type: type,
      confidence: confidence,
      recordedAt: at,
      source: source,
    );

LocationSample _fix(
  int seconds, {
  required double east,
  double north = 0,
  double accuracy = 5,
  double? speed,
  double? speedAccuracy,
  bool gnss = true,
  ActivitySnapshot? activity,
  List<ActivitySnapshot> readings = const <ActivitySnapshot>[],
}) {
  final at = _t0.add(Duration(seconds: seconds));
  return LocationSample(
    latitude: _lat(north),
    longitude: _lon(east),
    capturedAt: at,
    horizontalAccuracy: accuracy,
    verticalAccuracy: gnss ? 3 : null,
    speed: speed,
    speedAccuracy: speedAccuracy,
    provider: 'fused',
    capturedActivity: activity,
    activityReadings: readings,
    nativeReceivedAt: at.add(const Duration(milliseconds: 200)),
    providerTimeDeltaMsAtReceipt: 200,
    mockDetectionAvailable: true,
  );
}

/// Feeds fixes to an engine and stores them as a repository would.
final class _Route {
  _Route({TrackingConfig? config, this.segmentStartedAt})
      : config = config ?? const TrackingConfig(),
        engine = RouteDecisionEngine(config ?? const TrackingConfig());

  final TrackingConfig config;
  final DateTime? segmentStartedAt;
  RouteDecisionEngine engine;
  final points = <TrackPoint>[];
  final steps = <DecisionStep>[];
  final stops = <TrackStop>[];

  TrackStop? get openStop {
    final last = stops.isEmpty ? null : stops.last;
    return last != null && last.isOpen ? last : null;
  }

  TrackPoint add(LocationSample sample) {
    final step = engine.decide(
      sample,
      segmentId: 'segment',
      segmentStartedAt: segmentStartedAt,
      readings: sample.activityReadings,
    );
    final point = _stored(sample, step, points.length + 1);
    engine.commit(step, point);
    points.add(point);
    steps.add(step);
    _apply(step.stopChange, point);
    return point;
  }

  /// Rebuilds the engine from every stored point, as after a restart.
  void restart() {
    engine = RouteDecisionEngine(config)
      ..restore(
        tail: points.map(RouteDecisionInputs.restoredFix).toList(),
        segmentId: 'segment',
        segmentStartedAt: segmentStartedAt,
        openStop: openStop,
      );
  }

  void _apply(TrackStopChange? change, TrackPoint point) {
    TrackStop stop({
      required String kind,
      required double latitude,
      required double longitude,
      required double sigma,
      required double radius,
      required DateTime startedAt,
      required DateTime lastSeenAt,
      DateTime? endedAt,
      required int evidence,
    }) =>
        TrackStop(
          id: 'stop-${stops.length}',
          trackId: 'track',
          segmentId: 'segment',
          kind: kind,
          latitude: latitude,
          longitude: longitude,
          centreSigmaMeters: sigma,
          radiusMeters: radius,
          startedAt: startedAt,
          lastSeenAt: lastSeenAt,
          endedAt: endedAt,
          evidenceCount: evidence,
          qualityPolicyVersion: 5,
        );
    switch (change) {
      case TrackStopOpen():
        stops.add(
          stop(
            kind: change.kind,
            latitude: change.latitude,
            longitude: change.longitude,
            sigma: change.centreSigmaMeters,
            radius: change.radiusMeters,
            startedAt: change.startedAt,
            lastSeenAt: point.capturedAt,
            evidence: change.priorEvidenceCount + 1,
          ),
        );
      case TrackStopRecord():
        stops.add(
          stop(
            kind: change.kind,
            latitude: change.latitude,
            longitude: change.longitude,
            sigma: change.centreSigmaMeters,
            radius: change.radiusMeters,
            startedAt: change.startedAt,
            lastSeenAt: change.lastSeenAt,
            endedAt: change.endedAt ?? point.capturedAt,
            evidence: change.evidenceCount,
          ),
        );
      case TrackStopExtend():
        final open = openStop!;
        stops[stops.length - 1] = stop(
          kind: open.kind,
          latitude: open.latitude,
          longitude: open.longitude,
          sigma: open.centreSigmaMeters,
          radius: open.radiusMeters,
          startedAt: open.startedAt,
          lastSeenAt: point.capturedAt,
          evidence: open.evidenceCount + 1,
        );
      case TrackStopClose(departure: final departure, :final endedAt):
        final open = openStop!;
        stops[stops.length - 1] = stop(
          kind: open.kind,
          latitude: open.latitude,
          longitude: open.longitude,
          sigma: open.centreSigmaMeters,
          radius: open.radiusMeters,
          startedAt: open.startedAt,
          lastSeenAt: open.lastSeenAt,
          endedAt: departure ? endedAt ?? point.capturedAt : open.lastSeenAt,
          evidence: open.evidenceCount,
        );
      case null:
        break;
    }
  }

  double get acceptedLength {
    final accepted = points.where((point) => point.accepted).toList();
    var length = 0.0;
    for (var i = 1; i < accepted.length; i += 1) {
      length += TrackGeodesy.sphericalHaversineMeters(
        accepted[i - 1].latitude,
        accepted[i - 1].longitude,
        accepted[i].latitude,
        accepted[i].longitude,
      );
    }
    return length;
  }
}

TrackPoint _stored(LocationSample sample, DecisionStep step, int sequence) =>
    TrackPoint(
      id: 'point-$sequence',
      trackId: 'track',
      segmentId: 'segment',
      sequence: sequence,
      latitude: sample.latitude,
      longitude: sample.longitude,
      horizontalAccuracy: sample.horizontalAccuracy,
      verticalAccuracy: sample.verticalAccuracy,
      speed: sample.speed,
      speedAccuracy: sample.speedAccuracy,
      capturedAt: sample.capturedAt,
      persistedAt: sample.capturedAt,
      activityType:
          sample.capturedActivity?.type ?? TrackingActivityType.unknown,
      activityConfidence: sample.capturedActivity?.confidence ?? 0,
      activitySource: sample.capturedActivity?.source,
      activityEvidenceState: sample.capturedActivity?.evidenceState ??
          ActivityEvidenceState.unavailable,
      activityRecordedAt: sample.capturedActivity?.recordedAt,
      activityReadings: sample.activityReadings,
      motionState: MotionState.unknown,
      provider: sample.provider,
      isMocked: false,
      mockDetectionAvailable: true,
      nativeReceivedAt: sample.nativeReceivedAt,
      providerTimeDeltaMsAtReceipt: sample.providerTimeDeltaMsAtReceipt,
      accepted: step.decision.acceptedForGeometry,
      qualityFlags: step.decision.qualityFlags,
      rejectionReason: step.decision.rejectionReason,
      qualityPolicyVersion: 5,
    );

/// Walks east at [speed] m/s from [fromEast] with a fix every [every]
/// seconds and a fresh walking reading on each fix.
List<LocationSample> _walk(
  int startSecond,
  int count, {
  double fromEast = 0,
  double north = 0,
  double speed = 1.25,
  int every = 6,
  double speedAccuracy = 0.2,
  bool readings = true,
}) =>
    <LocationSample>[
      for (var i = 0; i < count; i += 1)
        _fix(
          startSecond + i * every,
          east: fromEast + i * every * speed,
          north: north,
          speed: speed,
          speedAccuracy: speedAccuracy,
          activity: readings
              ? _reading(
                  TrackingActivityType.walking,
                  95,
                  _t0.add(Duration(seconds: startSecond + i * every)),
                )
              : null,
        ),
    ];

void main() {
  test('custom stop duration survives engine restart', () {
    final route = _Route(
      segmentStartedAt: _t0,
      config: const TrackingConfig(minimumStopDuration: Duration(minutes: 2)),
    );
    for (final second in <int>[0, 30, 60, 90, 119]) {
      route.add(_fix(second,
          east: 0,
          speed: 0.05,
          speedAccuracy: 0.1,
          activity: _reading(TrackingActivityType.stationary, 99,
              _t0.add(Duration(seconds: second)))));
    }
    expect(route.stops, isEmpty);
    route.restart();
    route.add(_fix(120,
        east: 0,
        speed: 0.05,
        speedAccuracy: 0.1,
        activity: _reading(TrackingActivityType.stationary, 99,
            _t0.add(const Duration(seconds: 120)))));
    expect(route.stops, hasLength(1));
  });
  test('stationary stay is not recorded before five minutes', () {
    final route = _Route(segmentStartedAt: _t0);
    for (final second in <int>[0, 60, 120, 180, 240, 299]) {
      route.add(_fix(second,
          east: 0,
          speed: 0.05,
          speedAccuracy: 0.1,
          activity: _reading(TrackingActivityType.stationary, 99,
              _t0.add(Duration(seconds: second)))));
      expect(route.stops, isEmpty);
    }
    route.add(_fix(300,
        east: 0,
        speed: 0.05,
        speedAccuracy: 0.1,
        activity: _reading(TrackingActivityType.stationary, 99,
            _t0.add(const Duration(seconds: 300)))));
    expect(route.stops, hasLength(1));
  });
  test('a re-acquisition excursion after a silence is held back (walk 09:08)',
      () {
    final route = _Route();
    // Walk 60 m, arrive, fall silent for 29 s.
    final arrival = _walk(0, 9, fromEast: -60);
    arrival.forEach(route.add);
    final arrivedAt = 48;
    // Three degraded fixes 100–140 m away, mutually consistent.
    final excursion = <LocationSample>[
      _fix(arrivedAt + 29,
          east: -93,
          north: 32,
          accuracy: 5.8,
          speed: 0.51,
          speedAccuracy: 11.1),
      _fix(arrivedAt + 35,
          east: -125,
          north: 35,
          accuracy: 6.8,
          speed: 3.58,
          speedAccuracy: 7.1),
      _fix(arrivedAt + 41,
          east: -133,
          north: 24,
          accuracy: 10.9,
          speed: 2.81,
          speedAccuracy: 5.8),
    ];
    for (final fix in excursion) {
      final point = route.add(fix);
      expect(point.accepted, isFalse);
      expect(point.rejectionReason, KinematicPolicy.kinematicOutlierReason);
    }
    // The true place: fixes within 20 m for over five minutes.
    for (var i = 0; i < 19; i += 1) {
      final point = route.add(
        _fix(
          arrivedAt + 48 + i * 18,
          east: (i.isEven ? -6.0 : 8.0) + i * 0.3,
          north: i.isEven ? 4.0 : -3.0,
          accuracy: 4.5,
          speed: 0.15,
          speedAccuracy: i.isEven ? 2.9 : 1.8,
          activity: _reading(
            TrackingActivityType.unknown,
            40,
            _t0.add(Duration(seconds: arrivedAt + 48 + i * 18)),
          ),
        ),
      );
      expect(point.accepted, isFalse, reason: 'held at the place');
      expect(point.rejectionReason, FixQualityIssue.stationaryHold);
    }
    expect(route.stops, hasLength(1));
    expect(route.openStop, isNotNull);
    // Walk on: the departure leaves the radius with a measured speed.
    final departAt = arrivedAt + 48 + 19 * 18;
    final onward = _walk(departAt, 10, fromEast: 0);
    final points = onward.map(route.add).toList();
    expect(points.where((point) => point.accepted), isNotEmpty);
    expect(route.openStop, isNull, reason: 'the departure closed the stop');
    // No excursion in the route: about 60 m in and about 70 m out.
    expect(route.acceptedLength, lessThan(160));
  });

  test(
      'a wrong first fix after an outage re-anchors on the agreeing fixes '
      '(goldhunga 09:55)', () {
    final route = _Route();
    for (var i = 0; i < 12; i += 1) {
      route.add(
        _fix(i * 5, east: i * 40.0, speed: 8, speedAccuracy: 1.0, accuracy: 4),
      );
    }
    // 335 s without fixes; the device moved about 150 m on and slowed down.
    const last = 55;
    final wrong = route.add(
      _fix(last + 335,
          east: 440 - 135, accuracy: 5.8, speed: 0, speedAccuracy: 3.2),
    );
    expect(wrong.accepted, isFalse);
    final far = route.add(
      _fix(last + 342,
          east: 440 + 150, accuracy: 6.3, speed: 0.36, speedAccuracy: 2.3),
    );
    expect(far.accepted, isFalse, reason: 'it disagrees with the wrong fix');
    final agreeing = route.add(
      _fix(last + 348,
          east: 440 + 168, accuracy: 4.7, speed: 0.31, speedAccuracy: 2.5),
    );
    expect(agreeing.accepted, isTrue,
        reason: 'usable and agrees with the last suspect');
    // No 135 m detour: the route goes on from the last good fix.
    expect(route.acceptedLength, lessThan(440 + 168 + 25));
  });

  test('a tunnel exit with a precise Doppler speed is accepted at once', () {
    final route = _Route();
    for (var i = 0; i < 8; i += 1) {
      route.add(_fix(i * 5, east: i * 50.0, speed: 10, speedAccuracy: 0.8));
    }
    final exit = route.add(
      _fix(35 + 60, east: 350 + 600, speed: 10, speedAccuracy: 0.8),
    );
    expect(exit.accepted, isTrue);
  });

  test('a tunnel exit with a broken Doppler speed is accepted within 30 s', () {
    final route = _Route();
    for (var i = 0; i < 8; i += 1) {
      route.add(_fix(i * 5, east: i * 50.0, speed: 10, speedAccuracy: 0.8));
    }
    DateTime? firstAccepted;
    for (var i = 0; i < 10; i += 1) {
      final point = route.add(
        _fix(95 + i * 5, east: 950 + i * 50.0, speed: 10, speedAccuracy: 6),
      );
      if (point.accepted) {
        firstAccepted = point.capturedAt;
        break;
      }
    }
    expect(firstAccepted, isNotNull);
    expect(
      firstAccepted!.difference(_t0.add(const Duration(seconds: 95))),
      lessThanOrEqualTo(const Duration(seconds: 35)),
    );
  });

  test('pocket sway inside the radius never ends a pause (mulpani 15:59)', () {
    final route = _Route();
    _walk(0, 6, fromEast: -40).forEach(route.add);
    // The last walking reading is at 30 s; Activity Recognition lags for up
    // to 30 s after a stop, during which fixes still move the route.
    final afterLag = <TrackPoint>[];
    for (var i = 0; i < 30; i += 1) {
      final second = 36 + i * 12;
      final point = route.add(
        _fix(
          second,
          east: (i % 3) * 2.0 - 2,
          north: (i % 2) * 3.0,
          accuracy: 4.5,
          speed: i.isEven ? 0.75 : 0.64,
          speedAccuracy: i.isEven ? 0.24 : 0.30,
          activity: _reading(
            TrackingActivityType.unknown,
            40,
            _t0.add(Duration(seconds: second)),
          ),
        ),
      );
      if (second > 30 + 30) afterLag.add(point);
    }
    expect(
      afterLag.where((point) => point.accepted),
      isEmpty,
      reason: 'a 0.64-0.75 m/s pocket-sway speed measured to 0.24-0.30 m/s '
          'has a lower bound below 0.4 m/s: it never ends the pause',
    );
    expect(route.stops, hasLength(1), reason: 'five quiet minutes make a stop');
  });

  test(
      'one walking reading inside the radius keeps the pause; confirmed '
      'activity outside it departs', () {
    final route = _Route();
    _walk(0, 5, fromEast: -30).forEach(route.add);
    // Quiet at the place once Activity Recognition caught up (readings at
    // 0-24 s), then a lone walking reading 10 m out, inside the radius.
    for (final second in <int>[60, 75, 90]) {
      final quiet = route.add(_fix(second,
          east: 2,
          accuracy: 4,
          speed: 0.1,
          speedAccuracy: 1.5,
          activity: _reading(TrackingActivityType.unknown, 40,
              _t0.add(Duration(seconds: second)))));
      expect(quiet.accepted, isFalse);
    }
    final lone = route.add(_fix(105,
        east: 10,
        accuracy: 4,
        speed: 0.25,
        speedAccuracy: 1.5,
        activity: _reading(TrackingActivityType.walking, 87,
            _t0.add(const Duration(seconds: 105)))));
    expect(lone.accepted, isFalse, reason: 'one reading never ends a stay');
    // Walking away with readings but an imprecise Doppler speed: confirmed
    // activity on the second consecutive outside fix, farther out.
    final away = <TrackPoint>[
      for (var i = 0; i < 4; i += 1)
        route.add(_fix(120 + i * 6,
            east: 30.0 + i * 8,
            accuracy: 4,
            speed: 1.2,
            speedAccuracy: 1.5,
            activity: _reading(TrackingActivityType.walking, 95,
                _t0.add(Duration(seconds: 120 + i * 6))))),
    ];
    expect(away.first.accepted, isFalse);
    expect(away.any((point) => point.accepted), isTrue);
  });

  test(
      'a still stop with a secondary cluster stays one stop (bhotechaur 18:07)',
      () {
    final route = _Route();
    _walk(0, 5, fromEast: -30).forEach(route.add);
    var second = 30;
    ActivitySnapshot still(int at) => _reading(
        TrackingActivityType.stationary, 99, _t0.add(Duration(seconds: at)));
    // A confirmed still stop.
    for (var i = 0; i < 17; i += 1) {
      route.add(_fix(second,
          east: i.isEven ? 3 : -2,
          north: i.isEven ? -2 : 2,
          accuracy: 4,
          speed: 0.05,
          speedAccuracy: 0.2,
          activity: still(second)));
      second += 20;
    }
    expect(route.openStop, isNotNull);
    // Fixes flip to a cluster 120 m away with an optimistic accuracy and a
    // zero placeholder speed, while the phone lies still.
    for (var i = 0; i < 8; i += 1) {
      final secondary = i.isEven;
      final point = route.add(_fix(second,
          east: secondary ? 115 : 1,
          north: secondary ? 31 : 1,
          accuracy: secondary ? 6.2 : 5,
          speed: 0,
          speedAccuracy: 2.0,
          activity: still(second)));
      expect(point.accepted, isFalse, reason: 'no departure at $second s');
      second += 20;
    }
    expect(route.stops, hasLength(1));
    expect(route.openStop, isNotNull);
  });

  test(
      'a crawl with one GNSS fix and a network fix is no stop (bhotechaur 16:07)',
      () {
    final route = _Route();
    for (var i = 0; i < 6; i += 1) {
      route.add(_fix(i * 5,
          east: i * 25.0,
          speed: 5,
          speedAccuracy: 1.2,
          activity: _reading(TrackingActivityType.inVehicle, 96,
              _t0.add(Duration(seconds: i * 5)))));
    }
    route.add(_fix(31, east: 128, speed: 0, speedAccuracy: 1.4));
    route.add(_fix(80,
        east: 122,
        north: -8,
        accuracy: 3.7,
        speed: 0.1,
        speedAccuracy: 0.6,
        activity: _reading(TrackingActivityType.stationary, 42,
            _t0.add(const Duration(seconds: 80)))));
    // Four minutes later a network fix (no speed or vertical accuracy).
    route.add(_fix(305, east: 100, north: -3, accuracy: 16.8, gnss: false));
    // After the silence the first far fix waits for one that agrees with it.
    final first = route.add(_fix(343,
        east: 128 + 290,
        speed: 3.68,
        speedAccuracy: 1.7,
        activity: _reading(TrackingActivityType.inVehicle, 92,
            _t0.add(const Duration(seconds: 343)))));
    expect(first.accepted, isFalse);
    final departure = route.add(_fix(348,
        east: 128 + 309,
        speed: 3.85,
        speedAccuracy: 1.4,
        activity: _reading(TrackingActivityType.inVehicle, 92,
            _t0.add(const Duration(seconds: 348)))));
    expect(departure.accepted, isTrue);
    expect(route.stops, isEmpty);
    expect(route.steps.last.stayExplainsGap, isFalse,
        reason: 'the gap stays visible: nothing shows the vehicle stayed');
  });

  test(
      'without any evidence a walk keeps its fixes and five confined minutes '
      'make a stop', () {
    final route = _Route();
    final walk = _walk(0, 12, speed: 1, every: 5, readings: false)
        .map((fix) => _fix(
              fix.capturedAt.difference(_t0).inSeconds,
              east: _eastOf(fix),
            ))
        .toList();
    final walked = walk.map(route.add).toList();
    expect(walked.every((point) => point.accepted), isTrue);
    for (var i = 0; i < 65; i += 1) {
      route.add(
          _fix(60 + i * 5, east: 55 + (i % 3) * 1.5, north: (i % 2) * 2.0));
    }
    expect(route.stops, hasLength(1));
  });

  test('a stay at the start of a segment counts from when recording began', () {
    final startedAt = _t0;
    final route = _Route(segmentStartedAt: startedAt);
    for (var i = 0; i < 19; i += 1) {
      route.add(_fix(44 + i * 15,
          east: (i % 3) * 3.0,
          north: (i % 2) * 2.0,
          accuracy: i == 0 ? 14.6 : 5,
          speed: 0.1,
          speedAccuracy: 0.6,
          activity: _reading(TrackingActivityType.unknown, 40,
              _t0.add(Duration(seconds: 44 + i * 15)))));
    }
    expect(route.stops, hasLength(1));
    expect(route.stops.single.startedAt, startedAt);
  });

  test(
      'a measured standstill starts a stay before the walking readings catch '
      'up, and a stay left just before the first fix after a silence is a '
      'stop (goldhunga 11:49)', () {
    final route = _Route();
    _walk(0, 13, fromEast: -156, speed: 1.3, every: 10).forEach(route.add);
    // 10 s after the last walking fix and reading, 7 m on: 0.12 ± 0.14 m/s.
    final still = route.add(_fix(130,
        east: 7,
        speed: 0.12,
        speedAccuracy: 0.14,
        activity: _reading(TrackingActivityType.unknown, 40,
            _t0.add(const Duration(seconds: 130)))));
    expect(still.accepted, isFalse,
        reason: 'the standstill is newer than the readings');
    expect(still.rejectionReason, FixQualityIssue.stationaryHold);
    // More than five minutes without fixes, then a ride from the place.
    final departure = route.add(_fix(452,
        east: 55,
        accuracy: 3.8,
        speed: 6.27,
        speedAccuracy: 1.09,
        activity: _reading(TrackingActivityType.inVehicle, 100,
            _t0.add(const Duration(seconds: 445)))));
    expect(departure.accepted, isTrue);
    expect(route.steps.last.stopChange, isA<TrackStopRecord>());
    final stop = route.stops.single;
    expect(stop.startedAt, _t0.add(const Duration(seconds: 120)));
    expect(stop.endedAt, departure.capturedAt);
    expect(route.steps.last.stayExplainsGap, isTrue);
  });

  test(
      'a stay after a silence that followed a moving fix counts its two '
      'minutes from the fixes after the silence (goldhunga 11:04)', () {
    final route = _Route();
    for (var i = 0; i < 6; i += 1) {
      route.add(_fix(i * 5,
          east: -180 + i * 30.0,
          speed: 6,
          speedAccuracy: 1.1,
          activity: _reading(TrackingActivityType.inVehicle, 96,
              _t0.add(Duration(seconds: i * 5)))));
    }
    // The last fix still moves; then 38 s without fixes.
    route.add(_fix(30,
        east: 0,
        accuracy: 2,
        speed: 1.61,
        speedAccuracy: 1.6,
        activity: _reading(TrackingActivityType.unknown, 40,
            _t0.add(const Duration(seconds: 30)))));
    // 52 s standing at the place, then a slow walk back with readings.
    for (final (second, east) in <(int, double)>[
      (68, 2),
      (78, -2),
      (113, 1),
      (120, -1)
    ]) {
      final point = route.add(_fix(second,
          east: east,
          accuracy: 2,
          speed: 0.6,
          speedAccuracy: 0.6,
          activity: _reading(TrackingActivityType.unknown, 40,
              _t0.add(Duration(seconds: second)))));
      expect(point.accepted, isFalse);
    }
    for (var i = 0; i < 7; i += 1) {
      route.add(_fix(127 + i * 10,
          east: -4 - i * 6.0,
          accuracy: 4.5,
          speed: 0.6,
          speedAccuracy: 0.2,
          activity: _reading(TrackingActivityType.walking, 92,
              _t0.add(Duration(seconds: 127 + i * 10)))));
    }
    expect(route.stops, isEmpty,
        reason: 'under a minute and a half since the silence: no stop');
    expect(route.points.last.accepted, isTrue,
        reason: 'the walk left the pause');
  });

  test(
      'a stay that becomes a stop as it is left explains its silent gap as a '
      'stop (bhotechaur 13:25)', () {
    final route = _Route();
    for (var i = 0; i < 6; i += 1) {
      route.add(_fix(i * 5,
          east: -150 + i * 30.0,
          speed: 6,
          speedAccuracy: 1.0,
          activity: _reading(TrackingActivityType.inVehicle, 96,
              _t0.add(Duration(seconds: i * 5)))));
    }
    for (final second in <int>[45, 60, 80, 95, 110]) {
      route.add(_fix(second,
          east: (second % 3) - 1.0,
          accuracy: 4,
          speed: 0.1,
          speedAccuracy: 0.3,
          activity: _reading(TrackingActivityType.unknown, 40,
              _t0.add(Duration(seconds: second)))));
    }
    expect(route.stops, isEmpty, reason: 'not yet five minutes');
    // Later a ride 213 m away at 8.3 m/s.
    final departure = route.add(_fix(400,
        east: 213,
        accuracy: 4.8,
        speed: 8.3,
        speedAccuracy: 0.13,
        activity: _reading(TrackingActivityType.inVehicle, 96,
            _t0.add(const Duration(seconds: 395)))));
    expect(departure.accepted, isTrue);
    expect(route.steps.last.stopChange, isA<TrackStopRecord>());
    expect(route.steps.last.stayExplainsGap, isTrue,
        reason: '188 m beyond the radius at 8.3 m/s took 23 s: the stop '
            'explains the silence');
  });

  test(
      'a measured standstill outside a pause blocks an exit on lagging '
      'readings (bhotechaur 15:05)', () {
    final route = _Route();
    _walk(0, 5, fromEast: -30).forEach(route.add);
    for (final second in <int>[60, 75, 90]) {
      final quiet = route.add(_fix(second,
          east: 2,
          accuracy: 4,
          speed: 0.1,
          speedAccuracy: 1.5,
          activity: _reading(TrackingActivityType.unknown, 40,
              _t0.add(Duration(seconds: second)))));
      expect(quiet.accepted, isFalse);
    }
    final out = route.add(_fix(110,
        east: 30,
        accuracy: 10,
        speed: 0.81,
        speedAccuracy: 0.61,
        activity: _reading(TrackingActivityType.walking, 100,
            _t0.add(const Duration(seconds: 109)),
            source: 'android_activity_transition')));
    expect(out.rejectionReason, FixQualityIssue.stationaryOutlier);
    final standing = route.add(_fix(131,
        east: 33,
        accuracy: 4,
        speed: 0.09,
        speedAccuracy: 0.11,
        activity: _reading(TrackingActivityType.unknown, 40,
            _t0.add(const Duration(seconds: 122)))));
    expect(standing.accepted, isFalse,
        reason: 'a 0.09 ± 0.11 m/s fix is standing, whatever the readings say');
    expect(standing.rejectionReason, FixQualityIssue.stationaryOutlier);
    expect(route.engine.stayCurrent, isTrue);
  });

  test(
      'confirmed walking with a measured speed ends a pause inside its '
      'radius, so the walk on keeps its vertices (slow stroll)', () {
    final route = _Route();
    _walk(0, 6, fromEast: -30, speed: 1, every: 5).forEach(route.add);
    // Standing: a precise Doppler speed shows the device still at once.
    final standing = route.add(_fix(40,
        east: -4,
        speed: 0.1,
        speedAccuracy: 0.2,
        activity: _reading(TrackingActivityType.unknown, 40,
            _t0.add(const Duration(seconds: 40)))));
    expect(standing.rejectionReason, FixQualityIssue.stationaryHold);
    // Walking on, still inside the 25 m radius.
    final onward = <TrackPoint>[
      for (var i = 0; i < 4; i += 1)
        route.add(_fix(80 + i * 5,
            east: (i + 1) * 5.0,
            speed: 1,
            speedAccuracy: 0.22,
            activity: _reading(TrackingActivityType.walking, 92,
                _t0.add(Duration(seconds: 80 + i * 5))))),
    ];
    expect(onward.first.accepted, isFalse, reason: 'one reading is not enough');
    expect(onward[1].accepted, isTrue, reason: 'confirmed by a second reading');
    expect(onward.skip(1).every((point) => point.accepted), isTrue);
    expect(route.stops, isEmpty);
  });

  test(
      'a fix after a long silence inside the radius makes the stay a stop '
      'before its walking can end it (bhotechaur 18:16)', () {
    final route = _Route();
    _walk(0, 5, fromEast: -30).forEach(route.add);
    for (final second in <int>[55, 87, 97, 157]) {
      route.add(_fix(second,
          east: (second % 3) - 1.0,
          accuracy: 6,
          speed: 0.1,
          speedAccuracy: 1.5,
          activity: _reading(TrackingActivityType.unknown, 40,
              _t0.add(Duration(seconds: second)))));
    }
    expect(route.stops, isEmpty);
    // Sixteen minutes without fixes; then a walking transition and a walking
    // fix 9 m from the place.
    final walking = route.add(_fix(1150,
        east: 9,
        accuracy: 6,
        speed: 0.88,
        speedAccuracy: 0.22,
        activity: _reading(TrackingActivityType.walking, 100,
            _t0.add(const Duration(seconds: 1149)),
            source: 'android_activity_transition')));
    expect(walking.accepted, isFalse);
    expect(route.steps.last.stopChange, isA<TrackStopOpen>());
    expect(route.openStop, isNotNull,
        reason: 'walking inside a stop is part of it');
    // The ride away ends it.
    final away = <TrackPoint>[
      for (var i = 0; i < 3; i += 1)
        route.add(_fix(1260 + i * 5,
            east: 40.0 + i * 30,
            speed: 6,
            speedAccuracy: 1,
            activity: _reading(TrackingActivityType.inVehicle, 96,
                _t0.add(Duration(seconds: 1260 + i * 5))))),
    ];
    expect(away.any((point) => point.accepted), isTrue);
    expect(route.openStop, isNull);
    expect(route.stops.single.endedAt, isNotNull);
  });

  ActivitySnapshot still(int second, [int confidence = 100]) => _reading(
        TrackingActivityType.stationary,
        confidence,
        _t0.add(Duration(seconds: second)),
      );
  ActivitySnapshot walking(int second) => _reading(
        TrackingActivityType.walking,
        95,
        _t0.add(Duration(seconds: second)),
      );
  ActivitySnapshot driving(int second) => _reading(
        TrackingActivityType.inVehicle,
        95,
        _t0.add(Duration(seconds: second)),
      );
  int second(DateTime at) => at.difference(_t0).inSeconds;

  group('ACC-1 a visit without satellite fixes', () {
    // Walks 60 m east, reaching the door (east 0) at second 48.
    const door = 48;

    void leaves(_Route route, int at) =>
        _walk(at, 14, fromEast: 20).forEach(route.add);

    test('is a stop when only Wi-Fi fixes arrive', () {
      final route = _Route();
      _walk(0, 9, fromEast: -60).forEach(route.add);
      for (var i = 1; i <= 40; i += 1) {
        final at = door + i * 60;
        route.add(_fix(at,
            east: i.isEven ? 24.0 : 18.0,
            north: 12,
            accuracy: 16,
            gnss: false,
            activity: still(at)));
      }
      leaves(route, door + 41 * 60);
      expect(route.stops, hasLength(1));
      final stop = route.stops.single;
      expect(second(stop.startedAt), inInclusiveRange(door, door + 90));
      expect(second(stop.endedAt!), greaterThan(door + 40 * 60));
      expect((stop.longitude - _lon(0)).abs() * _metersPerDegree, lessThan(1),
          reason: 'Wi-Fi fixes never move the centre');
      expect(stop.latitude, closeTo(_lat(0), 1e-6));
    });

    test('is a stop when every indoor fix is too inaccurate to accept', () {
      final route = _Route();
      _walk(0, 9, fromEast: -60).forEach(route.add);
      for (var i = 1; i <= 40; i += 1) {
        final at = door + i * 60;
        route.add(_fix(at,
            east: 30,
            north: 20,
            accuracy: 45,
            gnss: false,
            activity: still(at)));
      }
      // The first good fix already carries the walking readings.
      final leftAt = door + 41 * 60;
      route.add(_fix(leftAt,
          east: 60,
          speed: 1.3,
          speedAccuracy: 0.3,
          readings: <ActivitySnapshot>[
            walking(leftAt - 40),
            walking(leftAt - 20),
          ],
          activity: walking(leftAt)));
      expect(route.stops, hasLength(1));
      expect(second(route.stops.single.startedAt),
          inInclusiveRange(door, door + 90));
      expect(second(route.stops.single.endedAt!), greaterThan(door + 2400));
      expect(route.points.last.accepted, isTrue);
    });

    test('is a stop when the phone falls silent and the readings show it', () {
      // The 16-minute stay of 2026-11-05: no fix until the phone is already
      // in a vehicle again, 2 m from where it fell silent.
      final route = _Route();
      _walk(0, 9, fromEast: -60).forEach(route.add);
      const back = door + 970;
      route.add(_fix(back,
          east: 2,
          accuracy: 10,
          gnss: false,
          readings: <ActivitySnapshot>[
            for (var at = door + 20; at < back - 60; at += 30) still(at),
            driving(back - 50),
            driving(back - 20),
          ],
          activity: driving(back)));
      expect(route.stops, hasLength(1));
      final stop = route.stops.single;
      expect(second(stop.startedAt), inInclusiveRange(door, door + 30));
      expect(second(stop.endedAt!), back - 50,
          reason: 'it ended when the readings show the phone moving');
      expect(route.steps.last.stayExplainsGap, isTrue);
    });

    test('is no stop where the phone fell silent while still riding', () {
      final route = _Route();
      for (var i = 0; i < 12; i += 1) {
        route.add(_fix(i * 5,
            east: i * 60.0,
            speed: 12,
            speedAccuracy: 0.4,
            activity: driving(i * 5)));
      }
      // Silent from second 55; still for ten minutes, but two minutes on.
      route.add(_fix(900,
          east: 11 * 60.0 + 1900,
          speed: 12,
          speedAccuracy: 0.4,
          readings: <ActivitySnapshot>[
            for (var at = 180; at < 800; at += 30) still(at),
            driving(810),
            driving(840),
          ],
          activity: driving(900)));
      expect(route.points.last.accepted, isTrue);
      expect(route.stops, isEmpty,
          reason: 'where it stood during the silence is not known');
    });

    test('needs the still evidence to last the stop minimum', () {
      final route = _Route();
      _walk(0, 9, fromEast: -60).forEach(route.add);
      for (var i = 1; i <= 4; i += 1) {
        final at = door + i * 60;
        route.add(
            _fix(at, east: 12, accuracy: 16, gnss: false, activity: still(at)));
      }
      leaves(route, door + 5 * 60 - 10);
      expect(route.stops, isEmpty);
    });

    test('decides the same after a restart at any fix', () {
      List<LocationSample> scenario() => <LocationSample>[
            ..._walk(0, 9, fromEast: -60),
            for (var i = 1; i <= 9; i += 1)
              _fix(door + i * 60,
                  east: 20,
                  accuracy: i % 3 == 0 ? 45 : 16,
                  gnss: false,
                  activity: still(door + i * 60)),
            ..._walk(door + 600, 14, fromEast: 20),
          ];
      final straight = _Route();
      scenario().forEach(straight.add);
      expect(straight.stops, hasLength(1));
      for (final every in <int>[1, 4]) {
        final restarted = _Route();
        final fixes = scenario();
        for (var i = 0; i < fixes.length; i += 1) {
          if (i > 0 && i % every == 0) restarted.restart();
          restarted.add(fixes[i]);
        }
        expect(
          restarted.points.map((p) => '${p.accepted}/${p.rejectionReason}'),
          straight.points.map((p) => '${p.accepted}/${p.rejectionReason}'),
        );
        expect(
            restarted.stops.single.startedAt, straight.stops.single.startedAt);
        expect(restarted.stops.single.endedAt, straight.stops.single.endedAt);
      }
    });
  });

  group('ACC-7 a stop the phone left during an outage', () {
    _Route stopped() {
      final route = _Route(segmentStartedAt: _t0);
      for (var at = 0; at <= 1800; at += 60) {
        route.add(_fix(at,
            east: 0, speed: 0.05, speedAccuracy: 0.3, activity: still(at)));
      }
      expect(route.openStop, isNotNull);
      return route;
    }

    test('ends at the first moving reading of the silence', () {
      final route = stopped();
      route.add(_fix(5400,
          east: 15000,
          speed: 14,
          speedAccuracy: 0.4,
          readings: <ActivitySnapshot>[
            still(1860),
            driving(2100),
            driving(2130),
            driving(4000),
          ],
          activity: driving(5400)));
      expect(route.points.last.accepted, isTrue);
      expect(route.steps.last.stayExplainsGap, isFalse);
      expect(second(route.stops.single.endedAt!), 2100);
    });

    test('ends at its last held fix without any reading', () {
      final route = stopped();
      route.add(_fix(5400, east: 15000, speed: 14, speedAccuracy: 0.4));
      expect(route.points.last.accepted, isTrue);
      expect(second(route.stops.single.endedAt!), 1800);
    });
  });

  group('ACC-3 an iPhone walk, where Core Motion reports only changes', () {
    ActivitySnapshot motion(TrackingActivityType type, int at) => _reading(
          type,
          100,
          _t0.add(Duration(seconds: at)),
          source: 'ios_core_motion_activity',
        );

    /// Fixes every 6 s at 1.3 m/s with an imprecise Doppler speed, all
    /// carrying the one walking reading from second 0.
    List<LocationSample> walk(int from, int count, double fromEast) =>
        <LocationSample>[
          for (var i = 0; i < count; i += 1)
            _fix(from + i * 6,
                east: fromEast + i * 7.8,
                north: i.isEven ? 1.5 : -1.5,
                speed: 1.3,
                speedAccuracy: 0.6,
                activity: motion(TrackingActivityType.walking, 0)),
        ];

    test('keeps its fixes', () {
      final route = _Route();
      walk(0, 100, 0).forEach(route.add);
      final accepted = route.points.where((point) => point.accepted).length;
      expect(accepted, greaterThanOrEqualTo(95));
    });

    test('keeps them after a wait Core Motion did not report', () {
      final route = _Route();
      walk(0, 20, 0).forEach(route.add);
      const east = 19 * 7.8;
      for (var i = 1; i <= 5; i += 1) {
        route.add(_fix(114 + i * 6,
            east: east,
            speed: 0,
            speedAccuracy: 0.4,
            activity: motion(TrackingActivityType.walking, 0)));
      }
      walk(150, 30, east + 7.8).forEach(route.add);
      final after = route.points.sublist(25);
      expect(after.where((point) => point.accepted).length,
          greaterThanOrEqualTo(24));
    });

    test('a wait it does report still becomes a stop', () {
      final route = _Route();
      walk(0, 20, 0).forEach(route.add);
      const east = 19 * 7.8;
      for (var i = 1; i <= 22; i += 1) {
        route.add(_fix(114 + i * 20,
            east: east + (i.isEven ? 6 : -4),
            speed: 0,
            speedAccuracy: 0.4,
            activity: motion(TrackingActivityType.stationary, 120)));
      }
      expect(route.stops, hasLength(1));
    });
  });

  group('ACC-3 a walk without the activity permission', () {
    /// Fixes every 10 s at 1.1 m/s, no readings at all.
    List<LocationSample> walk(int from, int count, double fromEast) =>
        <LocationSample>[
          for (var i = 0; i < count; i += 1)
            _fix(from + i * 10,
                east: fromEast + i * 11,
                north: i.isEven ? 1.5 : -1.5,
                speed: 1.1,
                speedAccuracy: 0.4),
        ];

    test('keeps its fixes when the speed is too imprecise to prove it', () {
      final route = _Route();
      walk(0, 60, 0).forEach(route.add);
      expect(route.points.where((point) => point.accepted).length,
          greaterThanOrEqualTo(58));
      expect(route.stops, isEmpty);
    });

    test('still finds a stay on it, and only the stay', () {
      final route = _Route();
      walk(0, 20, 0).forEach(route.add);
      const east = 19 * 11.0;
      for (var i = 1; i <= 48; i += 1) {
        route.add(_fix(190 + i * 10,
            east: east + (i.isEven ? 2 : -2), speed: 0.1, speedAccuracy: 0.4));
      }
      walk(680, 30, east + 11).forEach(route.add);
      final stop = route.stops.single;
      expect(
          stop.startedAt.difference(_t0).inSeconds, inInclusiveRange(180, 240));
      expect(
          stop.endedAt!.difference(_t0).inSeconds, inInclusiveRange(670, 770));
      // The stop ended with the first fix away from it; the walk proves itself
      // some fixes later.
      final after = route.points
          .where((point) => point.capturedAt.isAfter(stop.endedAt!))
          .toList();
      final walked = after.skipWhile((point) => !point.accepted).toList();
      expect(after.length - walked.length, lessThanOrEqualTo(3));
      expect(walked.every((point) => point.accepted), isTrue);
    });
  });

  group('ACC-4 fixes without accuracies for speed and height', () {
    /// A fix as Android 5 to 7.1 reports it.
    LocationSample old(int at,
            {required double east,
            required double speed,
            ActivitySnapshot? activity}) =>
        _fix(at,
            east: east,
            accuracy: 6,
            speed: speed,
            gnss: false,
            activity: activity);

    test('make a stop on an old phone', () {
      final route = _Route();
      for (var i = 0; i < 9; i += 1) {
        route.add(old(i * 6,
            east: -60 + i * 7.5, speed: 1.25, activity: walking(i * 6)));
      }
      for (var i = 1; i <= 24; i += 1) {
        route.add(old(48 + i * 20, east: i.isEven ? 3 : -2, speed: 0));
      }
      expect(route.stops, hasLength(1));
    });

    test('let a motorbike leave a wait on an old phone', () {
      final route = _Route();
      for (var i = 0; i < 12; i += 1) {
        route.add(
            old(i * 5, east: i * 50.0, speed: 10, activity: driving(i * 5)));
      }
      for (var i = 1; i <= 4; i += 1) {
        route.add(old(55 + i * 10,
            east: 550, speed: 0, activity: still(55 + i * 10)));
      }
      for (var i = 1; i <= 20; i += 1) {
        route.add(old(95 + i * 5,
            east: 550 + i * 50.0, speed: 10, activity: driving(95 + i * 5)));
      }
      final first = route.points.skip(16).firstWhere((point) => point.accepted);
      expect((first.longitude - _lon(550)) * _metersPerDegree,
          lessThanOrEqualTo(201));
    });

    test('let a vehicle leave a wait on Wi-Fi and cell fixes alone', () {
      final route = _Route(
        config: const TrackingConfig(accuracy: TrackingAccuracy.low),
      );
      LocationSample network(int at, double east, ActivitySnapshot activity) =>
          _fix(at, east: east, accuracy: 30, gnss: false, activity: activity);
      for (var i = 0; i < 6; i += 1) {
        route.add(network(i * 30, i * 300.0, driving(i * 30)));
      }
      for (var i = 1; i <= 14; i += 1) {
        route.add(network(
            150 + i * 30, 1500 + (i.isEven ? 15 : -10), still(150 + i * 30)));
      }
      expect(route.stops, hasLength(1));
      for (var i = 1; i <= 10; i += 1) {
        route.add(
            network(570 + i * 30, 1500 + i * 300.0, driving(570 + i * 30)));
      }
      final first = route.points.skip(20).firstWhere((point) => point.accepted);
      expect((first.longitude - _lon(1500)) * _metersPerDegree,
          lessThanOrEqualTo(601));
    });
  });

  test('a restart after any fix rebuilds the same decisions', () {
    List<LocationSample> scenario() => <LocationSample>[
          ..._walk(0, 9, fromEast: -60),
          _fix(77,
              east: -93,
              north: 32,
              accuracy: 5.8,
              speed: 0.51,
              speedAccuracy: 11.1),
          _fix(83,
              east: -125,
              north: 35,
              accuracy: 6.8,
              speed: 3.58,
              speedAccuracy: 7.1),
          for (var i = 0; i < 9; i += 1)
            _fix(96 + i * 18,
                east: (i.isEven ? -6.0 : 8.0),
                north: i.isEven ? 4.0 : -3.0,
                accuracy: 4.5,
                speed: 0.15,
                speedAccuracy: 1.8,
                activity: _reading(TrackingActivityType.unknown, 40,
                    _t0.add(Duration(seconds: 96 + i * 18)))),
          ..._walk(258, 10, fromEast: 0),
        ];
    final straight = _Route();
    scenario().forEach(straight.add);
    String decisions(_Route route) => route.points
        .map((point) => '${point.accepted}/${point.rejectionReason}')
        .join(',');
    for (final restartEvery in <int>[1, 3, 7]) {
      final restarted = _Route();
      final fixes = scenario();
      for (var i = 0; i < fixes.length; i += 1) {
        if (i > 0 && i % restartEvery == 0) restarted.restart();
        restarted.add(fixes[i]);
      }
      expect(decisions(restarted), decisions(straight),
          reason: 'restart every $restartEvery');
      expect(restarted.stops.length, straight.stops.length);
    }
  });
}

double _eastOf(LocationSample fix) =>
    (fix.longitude - _originLongitude) *
    _metersPerDegree *
    math.cos(_originLatitude * math.pi / 180);
