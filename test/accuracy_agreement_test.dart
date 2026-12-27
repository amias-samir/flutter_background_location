import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/route_reviewer.dart';
import 'package:flutter_test/flutter_test.dart';

import 'simulated_route_support.dart';

// Different phones on one trip record nearly the same route, and one phone's
// route is decided the same live, after a restart at any fix and in a later
// review. Random trips with generated coordinates only.

void main() {
  // Percent of the way their measured distances differ by, at most in 19 of 20
  // trips: a walk's grows with the position error, so the two differ more.
  for (final (how, speed, apart) in const <(String, double, double)>[
    ('a ride', 8, 2),
    ('a walk', 1.3, 12),
  ]) {
    for (final (who, evidence) in const <(String, SimulatedEvidence)>[
      ('with readings', SimulatedEvidence.readings),
      ('without the permission', SimulatedEvidence.refused),
    ]) {
      test('two phones agree on $how, $who', () {
        final starts = <double>[];
        final ends = <double>[];
        final metres = <double>[];
        for (var seed = 1; seed <= 60; seed += 1) {
          final trip = _trip(seed, speed);
          // One measures its speed well; the other poorly, reports a second
          // later each time and is further off.
          final first = SimulatedRecording.of(
            trip,
            SimulatedPhone(
              vehicle: speed > 3,
              evidence: evidence,
              reception: SimulatedReception.values[seed % 3],
              waitNoise: 6,
            ),
            seed * 100 + 1,
          );
          final second = SimulatedRecording.of(
            trip,
            SimulatedPhone(
              vehicle: speed > 3,
              evidence: evidence,
              reception: SimulatedReception.values[seed ~/ 3 % 3],
              noise: 4,
              waitNoise: 9,
              speedAccuracy: 1.8,
              intervalSeconds: 6,
              waitIntervalSeconds: 21,
            ),
            seed * 100 + 2,
          );
          for (final recording in <SimulatedRecording>[first, second]) {
            expect(recording.route.stops, hasLength(2), reason: 'trip $seed');
          }
          for (var index = 0; index < 2; index += 1) {
            final a = first.route.stops[index];
            final b = second.route.stops[index];
            starts.add(
              (secondsOf(a.startedAt) - secondsOf(b.startedAt)).abs(),
            );
            ends.add((secondsOf(a.endedAt!) - secondsOf(b.endedAt!)).abs());
          }
          metres.add(
            100 *
                (first.route.distanceMeters - second.route.distanceMeters)
                    .abs() /
                trip.length,
          );
        }
        // The second one needs up to a minute longer to see the standstill.
        expect(quantile(starts, .95), lessThanOrEqualTo(60));
        expect(quantile(ends, .95), lessThanOrEqualTo(60));
        expect(quantile(metres, .95), lessThanOrEqualTo(apart));
      });
    }
  }

  test('live, restart and review decide alike', () {
    for (var seed = 1; seed <= 36; seed += 1) {
      final speed = const <double>[8, 1.3, 0.8][seed % 3];
      final trip = _trip(seed, speed);
      final phone = SimulatedPhone(
        vehicle: speed > 3,
        evidence: SimulatedEvidence.values[seed ~/ 3 % 3],
        reception: SimulatedReception.values[seed ~/ 2 % 3],
        waitNoise: 8,
        speedAccuracy: seed.isEven ? 0.4 : 1.8,
      );
      final live = SimulatedRecording.of(trip, phone, seed).route;
      final restarted = SimulatedRecording.of(trip, phone, seed,
              restartEvery: const <int>[1, 7, 13][seed % 3])
          .route;
      expect(_decisions(restarted.points), _decisions(live.points),
          reason: 'restarts on trip $seed');
      expect(_places(restarted.stops), _places(live.stops),
          reason: 'restarts on trip $seed');
      expect(restarted.distanceMeters, live.distanceMeters);

      final review = const RouteReviewer().review(
        trackId: 'track',
        points: live.points,
        segments: <TrackSegment>[
          TrackSegment(
            id: 'segment-1',
            trackId: 'track',
            segmentNumber: 1,
            status: TrackSegmentStatus.completed,
            startedAt: simulatedStart,
            distanceMeters: 0,
            acceptedPointCount: 0,
          ),
        ],
        epochs: const <String, TrackingConfigurationEpoch>{},
        fallbackConfig: const TrackingConfig(),
      );
      expect(
        review.keptPoints.map((point) => point.id),
        live.accepted.map((point) => point.id),
        reason: 'review of trip $seed',
      );
      expect(_places(review.stops), _places(live.stops),
          reason: 'review of trip $seed');
      expect(
          review.correctedDistanceMeters, closeTo(live.distanceMeters, 1e-6));
      expect(live.stops, hasLength(2), reason: 'trip $seed');
    }
  });

  test('a refused permission reads the same on Android and iPhone', () {
    for (var seed = 1; seed <= 12; seed += 1) {
      final speed = const <double>[8, 1.3, 0.8][seed % 3];
      final trip = _trip(seed, speed);
      final routes = <RouteRecorder>[
        for (final evidence in const <SimulatedEvidence>[
          SimulatedEvidence.refused,
          SimulatedEvidence.none,
        ])
          SimulatedRecording.of(
            trip,
            SimulatedPhone(
              vehicle: speed > 3,
              evidence: evidence,
              reception: SimulatedReception.values[seed ~/ 3 % 3],
              speedAccuracy: seed.isEven ? 0.4 : 1.8,
            ),
            seed,
          ).route,
      ];
      expect(_decisions(routes.last.points), _decisions(routes.first.points),
          reason: 'trip $seed');
      expect(_places(routes.last.stops), _places(routes.first.stops),
          reason: 'trip $seed');
    }
  });
}

SimulatedTrip _trip(int seed, double speed) => SimulatedTrip(
      seed,
      length: speed * 900,
      speed: speed,
      shortestLeg: 60,
      longestLeg: 200,
      waits: <SimulatedWait>[
        (atMeters: speed * 300, seconds: 420),
        (atMeters: speed * 600, seconds: 900),
      ],
    );

List<String> _decisions(List<TrackPoint> points) => <String>[
      for (final point in points)
        '${point.sequence} ${point.accepted} ${point.rejectionReason} '
            '${point.qualityFlags}',
    ];

List<Object?> _places(List<TrackStop> stops) => <Object?>[
      for (final stop in stops)
        <Object?>[
          stop.startedAt,
          stop.endedAt,
          stop.latitude,
          stop.longitude,
          stop.radiusMeters,
          stop.evidenceCount,
        ],
    ];
