/// Pure-Dart fakes for host unit and widget tests.
///
/// Import this library only from tests. The production package does not depend
/// on a platform channel, database, filesystem, map, or state-management
/// library when these fakes are used.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'flutter_background_location_tracker_advanced.dart';
import 'package:path/path.dart' as path_util;
import 'package:sqflite/sqflite.dart';

import 'src/storage/sqlite_track_repository.dart';

/// A wall and monotonic clock that advances only when the test asks it to.
final class DeterministicTrackingClock {
  DeterministicTrackingClock({
    DateTime? initialTime,
    int initialMonotonicNanos = 0,
  })  : _now = (initialTime ?? DateTime.utc(2026)).toUtc(),
        _monotonicNanos = initialMonotonicNanos;

  DateTime _now;
  int _monotonicNanos;

  DateTime call() => _now;
  int monotonicNanos() => _monotonicNanos;

  void advance(Duration duration) {
    if (duration.isNegative) {
      throw ArgumentError.value(duration, 'duration', 'Cannot go backwards.');
    }
    _now = _now.add(duration);
    _monotonicNanos += duration.inMicroseconds * 1000;
  }
}

/// Temporary canonical database fixture. Pass an FFI database factory in pure
/// Dart tests or the platform factory in integration tests.
final class TemporaryTrackRepositoryFixture {
  TemporaryTrackRepositoryFixture._(this.directory, this.repository);

  final Directory directory;
  final SqliteTrackRepository repository;

  static Future<TemporaryTrackRepositoryFixture> create({
    required DatabaseFactory databaseFactory,
    DateTime Function()? clock,
  }) async {
    final directory = await Directory.systemTemp.createTemp(
      'flutter_background_location_tracker_test_',
    );
    final repository = SqliteTrackRepository(
      path: path_util.join(directory.path, 'tracks.sqlite'),
      databaseFactoryOverride: databaseFactory,
      clock: clock,
      singleInstance: false,
    );
    await repository.initialize();
    return TemporaryTrackRepositoryFixture._(directory, repository);
  }

  Future<void> dispose() async {
    await repository.close();
    if (await directory.exists()) await directory.delete(recursive: true);
  }
}

/// Generated route samples around a synthetic origin, never a participant's
/// real trace.
final class SyntheticTrackingRoute {
  const SyntheticTrackingRoute(this.locations, this.activities);

  final List<LocationSample> locations;
  final List<ActivitySnapshot> activities;

  factory SyntheticTrackingRoute.walking({
    int pointCount = 20,
    DateTime? startedAt,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    return SyntheticTrackingRoute(
      List<LocationSample>.generate(
        pointCount,
        (index) => LocationSample(
          latitude: index * 0.00001,
          longitude: index * 0.00001,
          horizontalAccuracy: 5,
          capturedAt: start.add(Duration(seconds: index * 5)),
          provider: 'synthetic',
          eventId: 'synthetic-$index',
          mockDetectionAvailable: false,
        ),
        growable: false,
      ),
      <ActivitySnapshot>[
        ActivitySnapshot(
          type: TrackingActivityType.walking,
          confidence: 90,
          recordedAt: start,
        ),
      ],
    );
  }

  factory SyntheticTrackingRoute.stationary({
    int pointCount = 20,
    DateTime? startedAt,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    return SyntheticTrackingRoute(
      List<LocationSample>.generate(
        pointCount,
        (index) => LocationSample(
          latitude: (index.isEven ? 1 : -1) * 0.000001,
          longitude: (index % 3 - 1) * 0.000001,
          horizontalAccuracy: 8,
          capturedAt: start.add(Duration(seconds: index * 15)),
          provider: 'synthetic',
          eventId: 'stationary-$index',
          mockDetectionAvailable: false,
        ),
        growable: false,
      ),
      <ActivitySnapshot>[
        ActivitySnapshot(
          type: TrackingActivityType.stationary,
          confidence: 95,
          recordedAt: start,
        ),
      ],
    );
  }

  /// A long indoor stop with the error pattern of a 2026-10-18 field test.
  ///
  /// GNSS fixes wander several metres around the stop while reporting two to
  /// four metres of accuracy, about one fix in seven is a fused fix reporting
  /// 13 to 19 metres without Doppler, and the provider delivers a fix only
  /// after five metres of apparent movement. Periodic still readings arrive
  /// every five seconds with unknown, tilting, low-confidence and one spurious
  /// in-vehicle dip. Seeded; [origin] is a synthetic coordinate.
  factory SyntheticTrackingRoute.indoorStop({
    Duration duration = const Duration(minutes: 30),
    DateTime? startedAt,
    ({double latitude, double longitude}) origin = syntheticOrigin,
    int seed = 1,
    String eventPrefix = 'indoor-stop',
    String? trackId,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    final random = math.Random(seed);
    final noise = _GaussMarkovNoise(random, sigmaMeters: 4.5, tauSeconds: 30);
    final activities = <ActivitySnapshot>[];
    final locations = <LocationSample>[];
    ActivitySnapshot? latest;
    (double, double)? delivered;
    final spuriousVehicleAt = duration.inSeconds ~/ 4 ~/ 5 * 5;
    for (var second = 0; second <= duration.inSeconds; second += 1) {
      final (east, north) = noise.next();
      if (second % 5 != 0) continue;
      final at = start.add(Duration(seconds: second));
      final roll = random.nextDouble();
      latest = second == spuriousVehicleAt
          ? _periodic(TrackingActivityType.inVehicle, 71, at, 'inVehicle')
          : roll < 0.12
              ? _periodic(TrackingActivityType.unknown, 40, at, 'unknown')
              : roll < 0.16
                  ? _periodic(TrackingActivityType.unknown, 100, at, 'tilting')
                  : roll < 0.24
                      ? _periodic(
                          TrackingActivityType.stationary,
                          36 + random.nextInt(18),
                          at,
                          'still',
                        )
                      : _periodic(
                          TrackingActivityType.stationary,
                          96 + random.nextInt(5),
                          at,
                          'still',
                        );
      activities.add(latest);
      final last = delivered;
      if (last != null &&
          math.sqrt(
                  math.pow(east - last.$1, 2) + math.pow(north - last.$2, 2)) <
              5) {
        continue;
      }
      delivered = (east, north);
      final fused = random.nextDouble() < 0.15;
      locations.add(
        _syntheticFix(
          origin: origin,
          east: east,
          north: north,
          at: at,
          accuracy: fused
              ? 13 + random.nextDouble() * 6
              : 2 + random.nextDouble() * 2,
          speed: fused ? null : 0,
          speedAccuracy: fused ? null : 2 + random.nextDouble() * 3,
          verticalAccuracy: fused ? null : 3,
          activity: latest,
          eventId: '$eventPrefix-${locations.length}',
          trackId: trackId,
        ),
      );
    }
    return SyntheticTrackingRoute(locations, activities);
  }

  /// The end of a long stop, as a 2026-10-18 field test recorded it.
  ///
  /// After [silence] without any fix, while Activity Recognition stays paused
  /// on its last still reading, comes a coarse network fix and then about a
  /// minute of GNSS re-acquisition fixes 35 to 100 metres off that report 8 to
  /// 14 metres of accuracy and an inconclusive Doppler speed, converging back
  /// to the stop. With [depart], the route then leaves at motorbike speed
  /// with a clearly measured Doppler speed. Seeded and synthetic.
  factory SyntheticTrackingRoute.reacquisitionBurst({
    DateTime? startedAt,
    Duration silence = const Duration(minutes: 90),
    ({double latitude, double longitude}) origin = syntheticOrigin,
    int seed = 2,
    bool depart = true,
    String eventPrefix = 'reacquisition',
    String? trackId,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    final random = math.Random(seed);
    final burstAt = start.add(silence);
    final activities = <ActivitySnapshot>[
      _periodic(TrackingActivityType.stationary, 100, start, 'still'),
    ];
    final locations = <LocationSample>[];
    void fix(
      Duration offset,
      double east,
      double north, {
      required double accuracy,
      double? speed,
      double? speedAccuracy,
      double? verticalAccuracy = 3,
    }) {
      final at = burstAt.add(offset);
      final activity = activities.lastWhere(
        (reading) => !reading.recordedAt!.isAfter(at),
      );
      locations.add(
        _syntheticFix(
          origin: origin,
          east: east,
          north: north,
          at: at,
          accuracy: accuracy,
          speed: speed,
          speedAccuracy: speedAccuracy,
          verticalAccuracy: verticalAccuracy,
          activity: activity,
          eventId: '$eventPrefix-${locations.length}',
          trackId: trackId,
        ),
      );
    }

    fix(
      Duration.zero,
      -120,
      -158,
      accuracy: 373,
      speed: 0,
      speedAccuracy: 8.5,
      verticalAccuracy: null,
    );
    var bearing = random.nextDouble() * 2 * math.pi;
    for (var step = 1; step <= 12; step += 1) {
      if (step == 8) {
        activities.add(
          _periodic(
            TrackingActivityType.unknown,
            100,
            burstAt.add(const Duration(seconds: 38)),
            'tilting',
          ),
        );
      }
      bearing += (random.nextDouble() - 0.5) * 1.2;
      final range = 35 + random.nextDouble() * 65;
      fix(
        Duration(seconds: step * 5),
        range * math.sin(bearing),
        range * math.cos(bearing),
        accuracy: 8 + random.nextDouble() * 6,
        speed: 0,
        speedAccuracy: 3 + random.nextDouble() * 11,
      );
    }
    for (var step = 0; step < 12; step += 1) {
      final offset = Duration(seconds: 70 + step * 8);
      if (step % 2 == 0) {
        activities.add(
          _periodic(
            TrackingActivityType.unknown,
            40,
            burstAt.add(offset - const Duration(seconds: 2)),
            'unknown',
          ),
        );
      }
      final range = 2 + random.nextDouble() * 21;
      final angle = random.nextDouble() * 2 * math.pi;
      fix(
        offset,
        range * math.sin(angle),
        range * math.cos(angle),
        accuracy: 4 + random.nextDouble() * 7,
        speed: 0,
        speedAccuracy: 2 + random.nextDouble() * 2,
      );
    }
    if (depart) {
      final departAt = const Duration(seconds: 214);
      activities.add(
        _periodic(
          TrackingActivityType.unknown,
          100,
          burstAt.add(departAt - const Duration(seconds: 1)),
          'tilting',
        ),
      );
      for (var step = 0; step < 24; step += 1) {
        final offset = departAt + Duration(seconds: step * 5);
        if (step == 4 || step == 5) {
          activities.add(
            _periodic(
              TrackingActivityType.inVehicle,
              96,
              burstAt.add(offset - const Duration(seconds: 1)),
              'inVehicle',
            ),
          );
        }
        final distance = 30.0 * (step + 1);
        fix(
          offset,
          distance,
          distance * 0.25,
          accuracy: step == 0 ? 13 : 2,
          speed: 3.4 + math.min(step, 4) * 0.7,
          speedAccuracy: 1.2,
        );
      }
    }
    return SyntheticTrackingRoute(locations, activities);
  }

  /// A slow ride through a lane where the positions stop following the
  /// vehicle, as a 2026-10-18 field test recorded it.
  ///
  /// For about three minutes the fixes stay within 16 metres of the lane
  /// entrance with 4 to 14 metres of accuracy and an inconclusive Doppler
  /// speed; activity is unknown with walking and in-vehicle transitions, and a
  /// final fix catches up 96 metres away. There is no confident still
  /// evidence, so this is not a stop. Seeded and synthetic.
  factory SyntheticTrackingRoute.slowLaneRide({
    DateTime? startedAt,
    ({double latitude, double longitude}) origin = syntheticOrigin,
    int seed = 3,
    String eventPrefix = 'lane',
    String? trackId,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    final random = math.Random(seed);
    final activities = <ActivitySnapshot>[];
    final locations = <LocationSample>[];
    for (var step = 0; step < 14; step += 1) {
      final at = start.add(Duration(seconds: step * 14));
      final reading = step == 6
          ? ActivitySnapshot(
              type: TrackingActivityType.walking,
              confidence: 100,
              recordedAt: at.subtract(const Duration(seconds: 1)),
              source: 'android_activity_transition',
              rawType: 'walking',
            )
          : step == 12
              ? ActivitySnapshot(
                  type: TrackingActivityType.inVehicle,
                  confidence: 100,
                  recordedAt: at.subtract(const Duration(seconds: 1)),
                  source: 'android_activity_transition',
                  rawType: 'inVehicle',
                )
              : _periodic(
                  TrackingActivityType.unknown,
                  40,
                  at.subtract(const Duration(seconds: 1)),
                  'unknown',
                );
      activities.add(reading);
      final range = random.nextDouble() * 16;
      final angle = random.nextDouble() * 2 * math.pi;
      locations.add(
        _syntheticFix(
          origin: origin,
          east: range * math.sin(angle),
          north: range * math.cos(angle),
          at: at,
          accuracy: 4 + random.nextDouble() * 10,
          speed: random.nextDouble() * 1.5,
          speedAccuracy: 1.5 + random.nextDouble() * 12.5,
          verticalAccuracy: 3,
          activity: reading,
          eventId: '$eventPrefix-${locations.length}',
          trackId: trackId,
        ),
      );
    }
    locations.add(
      _syntheticFix(
        origin: origin,
        east: -55,
        north: 79,
        at: start.add(const Duration(seconds: 13 * 14 + 16)),
        accuracy: 6.2,
        speed: 0.8,
        speedAccuracy: 8.6,
        verticalAccuracy: 3,
        activity: activities.last,
        eventId: '$eventPrefix-${locations.length}',
        trackId: trackId,
      ),
    );
    return SyntheticTrackingRoute(locations, activities);
  }

  /// A stop with the phone in a pocket, as a 2026-10-19 field test recorded
  /// it at a temple and at home.
  ///
  /// The owner stands, sits or shifts about while outdoor-grade fixes report
  /// two to five metres of accuracy and wander several metres, delivered after
  /// five metres of apparent movement, with a precise Doppler speed near
  /// zero. Activity Recognition never reports confident still: readings are
  /// unknown, tilting or low-confidence still. Seeded and synthetic.
  factory SyntheticTrackingRoute.pocketStop({
    Duration duration = const Duration(minutes: 10),
    DateTime? startedAt,
    ({double latitude, double longitude}) origin = syntheticOrigin,
    int seed = 4,
    String eventPrefix = 'pocket-stop',
    String? trackId,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    final random = math.Random(seed);
    final noise = _GaussMarkovNoise(random, sigmaMeters: 5, tauSeconds: 30);
    final activities = <ActivitySnapshot>[];
    final locations = <LocationSample>[];
    (double, double)? delivered;
    for (var second = 0; second <= duration.inSeconds; second += 1) {
      final (east, north) = noise.next();
      if (second % 5 != 0) continue;
      final at = start.add(Duration(seconds: second));
      final roll = random.nextDouble();
      final reading = roll < 0.7
          ? _periodic(TrackingActivityType.unknown, 40, at, 'unknown')
          : roll < 0.9
              ? _periodic(TrackingActivityType.unknown, 100, at, 'tilting')
              : _periodic(
                  TrackingActivityType.stationary,
                  40 + random.nextInt(21),
                  at,
                  'still',
                );
      activities.add(reading);
      final last = delivered;
      if (last != null &&
          math.sqrt(
                  math.pow(east - last.$1, 2) + math.pow(north - last.$2, 2)) <
              5) {
        continue;
      }
      delivered = (east, north);
      locations.add(
        _syntheticFix(
          origin: origin,
          east: east,
          north: north,
          at: at,
          accuracy: 2.5 + random.nextDouble() * 2.5,
          speed: random.nextDouble() * 0.3,
          speedAccuracy: 0.12 + random.nextDouble() * 0.28,
          verticalAccuracy: 3,
          activity: reading,
          eventId: '$eventPrefix-${locations.length}',
          trackId: trackId,
        ),
      );
    }
    return SyntheticTrackingRoute(locations, activities);
  }

  /// Walking about inside one place, such as between rooms or around a
  /// temple courtyard: a loop of about eight metres at 0.8 m/s with on-foot
  /// readings and a precise walking Doppler speed, delivered every five metres.
  /// Part of a stop, not a journey. Seeded and synthetic.
  factory SyntheticTrackingRoute.placeWander({
    Duration duration = const Duration(minutes: 3),
    DateTime? startedAt,
    ({double latitude, double longitude}) origin = syntheticOrigin,
    int seed = 5,
    String eventPrefix = 'place-wander',
    String? trackId,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    final random = math.Random(seed);
    const loopRadius = 8.0;
    const speed = 0.8;
    final activities = <ActivitySnapshot>[];
    final locations = <LocationSample>[];
    (double, double)? delivered;
    for (var second = 0; second <= duration.inSeconds; second += 1) {
      final angle = speed * second / loopRadius;
      final east = loopRadius * math.sin(angle) + (random.nextDouble() - 0.5);
      final north = loopRadius * math.cos(angle) + (random.nextDouble() - 0.5);
      final at = start.add(Duration(seconds: second));
      if (second % 5 == 0) {
        activities.add(
          _periodic(
            TrackingActivityType.walking,
            85 + random.nextInt(13),
            at,
            'onFoot',
          ),
        );
      }
      final last = delivered;
      if (last != null &&
          math.sqrt(
                  math.pow(east - last.$1, 2) + math.pow(north - last.$2, 2)) <
              5) {
        continue;
      }
      delivered = (east, north);
      locations.add(
        _syntheticFix(
          origin: origin,
          east: east,
          north: north,
          at: at,
          accuracy: 3 + random.nextDouble() * 3,
          speed: speed + (random.nextDouble() - 0.5) * 0.3,
          speedAccuracy: 0.2 + random.nextDouble() * 0.1,
          verticalAccuracy: 3,
          activity: activities.last,
          eventId: '$eventPrefix-${locations.length}',
          trackId: trackId,
        ),
      );
    }
    return SyntheticTrackingRoute(locations, activities);
  }

  /// A motorbike stop at the roadside, as a 2026-10-19 field test recorded
  /// it.
  ///
  /// The bike arrives at 6 m/s with in-vehicle readings and stops for [stop]
  /// with the phone in a jacket pocket: activity is unknown, fixes report
  /// 1.7 to 4 metres of accuracy yet scatter about 8 metres per axis, so
  /// consecutive fixes land 10 to 25 metres apart, the provider reports
  /// exactly zero speed with a speed accuracy of 0.8 to 2.4 m/s, and fixes
  /// thin out the longer the stop lasts. With [depart], the bike leaves east
  /// at 6 m/s. Seeded and synthetic.
  factory SyntheticTrackingRoute.roadsideStop({
    Duration stop = const Duration(minutes: 6),
    DateTime? startedAt,
    ({double latitude, double longitude}) origin = syntheticOrigin,
    int seed = 6,
    bool depart = true,
    String eventPrefix = 'roadside',
    String? trackId,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    final random = math.Random(seed);
    final activities = <ActivitySnapshot>[];
    final locations = <LocationSample>[];
    void fix(
      DateTime at,
      double east,
      double north, {
      required double accuracy,
      required double speed,
      required double speedAccuracy,
      required ActivitySnapshot activity,
    }) =>
        locations.add(
          _syntheticFix(
            origin: origin,
            east: east,
            north: north,
            at: at,
            accuracy: accuracy,
            speed: speed,
            speedAccuracy: speedAccuracy,
            verticalAccuracy: 2,
            activity: activity,
            eventId: '$eventPrefix-${locations.length}',
            trackId: trackId,
          ),
        );

    // Arrival at 6 m/s, braking over the last ten seconds.
    const arrival = <(int, double, double)>[
      (0, -180, 6),
      (5, -150, 6),
      (10, -120, 6),
      (15, -90, 6),
      (20, -60, 6),
      (25, -30, 5.5),
      (30, -12, 3),
      (35, -3, 1.2),
    ];
    for (final (second, east, speed) in arrival) {
      final at = start.add(Duration(seconds: second));
      final reading = _periodic(
        TrackingActivityType.inVehicle,
        96,
        at.subtract(const Duration(seconds: 1)),
        'inVehicle',
      );
      activities.add(reading);
      fix(
        at,
        east,
        0,
        accuracy: 1.8,
        speed: speed,
        speedAccuracy: 1.2,
        activity: reading,
      );
    }

    // The stop: unknown readings every five seconds, scattered fixes with an
    // exactly zero speed that arrive less often as the stop goes on.
    final stopAt = start.add(const Duration(seconds: 40));
    for (var second = 0; second < stop.inSeconds; second += 5) {
      activities.add(
        _periodic(
          TrackingActivityType.unknown,
          40,
          stopAt.add(Duration(seconds: second)),
          'unknown',
        ),
      );
    }
    double gaussian() {
      final u1 = math.max(random.nextDouble(), 1e-12);
      return math.sqrt(-2 * math.log(u1)) *
          math.cos(2 * math.pi * random.nextDouble());
    }

    var offset = 5;
    while (offset < stop.inSeconds) {
      final at = stopAt.add(Duration(seconds: offset));
      fix(
        at,
        8 * gaussian(),
        8 * gaussian(),
        accuracy: 1.7 + random.nextDouble() * 2.3,
        speed: 0,
        speedAccuracy: 0.8 + random.nextDouble() * 1.6,
        activity: activities.lastWhere(
          (reading) => !reading.recordedAt!.isAfter(at),
        ),
      );
      offset +=
          offset < 120 ? 10 + random.nextInt(11) : 60 + random.nextInt(61);
    }

    if (depart) {
      final departAt = stopAt.add(stop);
      for (var step = 0; step < 12; step += 1) {
        final at = departAt.add(Duration(seconds: step * 5));
        final reading = _periodic(
          TrackingActivityType.inVehicle,
          96,
          at.subtract(const Duration(seconds: 1)),
          'inVehicle',
        );
        activities.add(reading);
        fix(
          at,
          30.0 * (step + 1),
          0,
          accuracy: 1.9,
          speed: 6,
          speedAccuracy: 1.2,
          activity: reading,
        );
      }
    }
    return SyntheticTrackingRoute(locations, activities);
  }

  /// A slow walk east with short pauses, which must keep its distance.
  ///
  /// [legs] walks of 20 to 40 metres at 1 m/s with on-foot readings and a
  /// precise walking Doppler speed, each followed by a pause of 30 to 90
  /// seconds with unknown readings and at most one jitter fix. Seeded and
  /// synthetic; the true path runs along the origin's latitude, so its length
  /// is the final fix's east offset.
  factory SyntheticTrackingRoute.slowStrollWithPauses({
    int legs = 6,
    DateTime? startedAt,
    ({double latitude, double longitude}) origin = syntheticOrigin,
    int seed = 7,
    String eventPrefix = 'stroll',
    String? trackId,
  }) {
    final start = (startedAt ?? DateTime.utc(2026)).toUtc();
    final random = math.Random(seed);
    final activities = <ActivitySnapshot>[];
    final locations = <LocationSample>[];
    var at = start;
    var east = 0.0;
    void fix({
      required double accuracy,
      required double speed,
      required double speedAccuracy,
      double north = 0,
    }) =>
        locations.add(
          _syntheticFix(
            origin: origin,
            east: east,
            north: north,
            at: at,
            accuracy: accuracy,
            speed: speed,
            speedAccuracy: speedAccuracy,
            verticalAccuracy: 3,
            activity: activities.lastWhere(
              (reading) => !reading.recordedAt!.isAfter(at),
            ),
            eventId: '$eventPrefix-${locations.length}',
            trackId: trackId,
          ),
        );

    activities.add(
      _periodic(TrackingActivityType.walking, 92, at, 'onFoot'),
    );
    fix(accuracy: 4, speed: 1, speedAccuracy: 0.25);
    for (var leg = 0; leg < legs; leg += 1) {
      final length = 20 + random.nextInt(21);
      for (var walked = 5; walked <= length; walked += 5) {
        at = at.add(const Duration(seconds: 5));
        east += 5;
        activities.add(
          _periodic(
            TrackingActivityType.walking,
            85 + random.nextInt(13),
            at.subtract(const Duration(milliseconds: 500)),
            'onFoot',
          ),
        );
        fix(
          accuracy: 3 + random.nextDouble() * 3,
          speed: 1 + (random.nextDouble() - 0.5) * 0.2,
          speedAccuracy: 0.2 + random.nextDouble() * 0.1,
        );
      }
      final pause = 30 + random.nextInt(61);
      for (var second = 5; second < pause; second += 5) {
        activities.add(
          _periodic(
            TrackingActivityType.unknown,
            40,
            at.add(Duration(seconds: second)),
            'unknown',
          ),
        );
      }
      if (random.nextBool()) {
        at = at.add(Duration(seconds: pause ~/ 2));
        fix(
          accuracy: 4,
          speed: 0.1,
          speedAccuracy: 0.2,
          north: (random.nextDouble() - 0.5) * 4,
        );
        at = at.add(Duration(seconds: pause - pause ~/ 2));
      } else {
        at = at.add(Duration(seconds: pause));
      }
    }
    return SyntheticTrackingRoute(locations, activities);
  }

  /// Synthetic origin of the field-test replicas, far from any real trace.
  static const ({double latitude, double longitude}) syntheticOrigin = (
    latitude: 0.5,
    longitude: 0.5,
  );

  /// This route followed by [next].
  SyntheticTrackingRoute followedBy(SyntheticTrackingRoute next) =>
      SyntheticTrackingRoute(
        <LocationSample>[...locations, ...next.locations],
        <ActivitySnapshot>[...activities, ...next.activities],
      );

  void emitTo(FakeTrackerAdapter adapter) {
    for (final activity in activities) {
      adapter.emitActivity(activity);
    }
    for (final location in locations) {
      adapter.emitLocation(location);
    }
  }

  /// Emits activities and locations interleaved by evidence time, the order
  /// a live device produces them.
  void emitChronologicallyTo(FakeTrackerAdapter adapter) {
    final pending = List<ActivitySnapshot>.of(activities)
      ..sort((a, b) => (a.recordedAt ?? DateTime.utc(0))
          .compareTo(b.recordedAt ?? DateTime.utc(0)));
    var next = 0;
    for (final location in locations) {
      while (next < pending.length &&
          !(pending[next].recordedAt ?? DateTime.utc(0))
              .isAfter(location.capturedAt)) {
        adapter.emitActivity(pending[next]);
        next += 1;
      }
      adapter.emitLocation(location);
    }
    for (; next < pending.length; next += 1) {
      adapter.emitActivity(pending[next]);
    }
  }

  static ActivitySnapshot _periodic(
    TrackingActivityType type,
    int confidence,
    DateTime at,
    String rawType,
  ) =>
      ActivitySnapshot(
        type: type,
        confidence: confidence,
        recordedAt: at,
        source: 'android_activity_recognition',
        rawType: rawType,
      );

  static LocationSample _syntheticFix({
    required ({double latitude, double longitude}) origin,
    required double east,
    required double north,
    required DateTime at,
    required double accuracy,
    required double? speed,
    required double? speedAccuracy,
    required double? verticalAccuracy,
    required ActivitySnapshot activity,
    required String eventId,
    required String? trackId,
  }) {
    const metersPerDegree = 111195.07973436875;
    final latitude = origin.latitude + north / metersPerDegree;
    final longitude = origin.longitude +
        east / (metersPerDegree * math.cos(origin.latitude * math.pi / 180));
    return LocationSample(
      latitude: latitude,
      longitude: longitude,
      capturedAt: at,
      horizontalAccuracy: accuracy,
      verticalAccuracy: verticalAccuracy,
      speed: speed,
      speedAccuracy: speedAccuracy,
      provider: 'fused',
      eventId: eventId,
      trackId: trackId,
      capturedActivity: activity,
      nativeReceivedAt: at.add(const Duration(milliseconds: 100)),
      providerTimeDeltaMsAtReceipt: 100,
      captureGenerationId: 'synthetic-generation',
      nativeLifecycle: TrackerLifecycle.tracking,
      mockDetectionAvailable: true,
    );
  }
}

/// Seeded first-order Gauss–Markov position error in metres, sampled at 1 Hz.
///
/// Phone errors are correlated for tens of seconds, which is why a still
/// phone's positions drift instead of scattering independently.
final class _GaussMarkovNoise {
  _GaussMarkovNoise(
    this._random, {
    required double sigmaMeters,
    required double tauSeconds,
  })  : _sigma = sigmaMeters,
        _rho = math.exp(-1 / tauSeconds);

  final math.Random _random;
  final double _sigma;
  final double _rho;
  double _east = 0;
  double _north = 0;

  (double, double) next() {
    final innovation = _sigma * math.sqrt(1 - _rho * _rho);
    _east = _rho * _east + innovation * _gaussian();
    _north = _rho * _north + innovation * _gaussian();
    return (_east, _north);
  }

  double _gaussian() {
    final u1 = math.max(_random.nextDouble(), 1e-12);
    final u2 = _random.nextDouble();
    return math.sqrt(-2 * math.log(u1)) * math.cos(2 * math.pi * u2);
  }
}

/// Common permission fixtures for readiness and settings tests.
abstract final class TrackingPermissionFixtures {
  static const ready = FakeTrackerAdapter.fullyReadyPermissionState;
  static const notDetermined = TrackingPermissionState(
    platform: 'fake',
    location: LocationPermissionLevel.unknown,
    locationServiceEnabled: true,
    preciseLocation: true,
    activityRecognitionGranted: false,
    notificationGranted: true,
  );
  static const foregroundOnly = TrackingPermissionState(
    platform: 'fake',
    location: LocationPermissionLevel.whileInUse,
    locationServiceEnabled: true,
    preciseLocation: true,
    activityRecognitionGranted: true,
    notificationGranted: true,
  );
  static const deniedForever = TrackingPermissionState(
    platform: 'fake',
    location: LocationPermissionLevel.deniedForever,
    locationServiceEnabled: true,
    preciseLocation: false,
    activityRecognitionGranted: false,
    notificationGranted: false,
  );
  static const servicesDisabled = TrackingPermissionState(
    platform: 'fake',
    location: LocationPermissionLevel.always,
    locationServiceEnabled: false,
    preciseLocation: true,
    activityRecognitionGranted: true,
    notificationGranted: true,
  );
}

/// In-memory export writer with optional deterministic failure injection.
final class FakeExportFileWriter implements ExportFileWriter {
  final Map<String, String> files = <String, String>{};
  Object? nextWriteError;
  Object? nextDeleteError;

  @override
  Future<String> write({
    required String fileName,
    required String contents,
    String? mimeType,
  }) async {
    final failure = nextWriteError;
    nextWriteError = null;
    if (failure != null) throw failure;
    final path = '/fake/$fileName';
    files[path] = contents;
    return path;
  }

  @override
  Future<void> delete(String path) async {
    final failure = nextDeleteError;
    nextDeleteError = null;
    if (failure != null) throw failure;
    files.remove(path);
  }
}

/// One recorded fake call with sanitized arguments.
final class FakeTrackingCall {
  const FakeTrackingCall(this.method, [this.arguments = const {}]);

  final String method;
  final Map<String, Object?> arguments;
}

/// Deterministic platform adapter for testing a real [TrackingClient].
final class FakeTrackerAdapter
    implements
        TrackerAdapter,
        StagedPermissionAdapter,
        NativeProtocolAdapter,
        TrackScopedNativeDataAdapter,
        StepCounterDiagnosticsAdapter {
  FakeTrackerAdapter({
    this.permissionState = fullyReadyPermissionState,
    this.capabilityReport = fullySupportedCapabilityReport,
    NativeTrackingProtocol? protocol,
  }) : protocol = protocol ?? NativeTrackingProtocol.legacy();

  static const fullyReadyPermissionState = TrackingPermissionState(
    platform: 'fake',
    location: LocationPermissionLevel.always,
    locationServiceEnabled: true,
    preciseLocation: true,
    activityRecognitionGranted: true,
    notificationGranted: true,
  );

  static const fullySupportedCapabilityReport = TrackingCapabilityReport(
    platform: 'fake',
    backgroundTracking: true,
    activityRecognition: true,
    mockDetection: true,
    pauseResume: true,
    adaptiveSampling: true,
    terminatedRecovery: false,
  );

  TrackingPermissionState permissionState;

  /// Answers one permission dialog: returns the permissions after it, which
  /// become [permissionState]. Without it a dialog changes nothing.
  TrackingPermissionState Function(TrackingReadinessAction action)?
      onPermissionStep;
  TrackingCapabilityReport capabilityReport;
  NativeTrackingProtocol protocol;
  final List<FakeTrackingCall> calls = <FakeTrackingCall>[];
  final Map<String, Object> failures = <String, Object>{};
  final List<LocationSample> pending = <LocationSample>[];
  final StreamController<LocationSample> _locations =
      StreamController<LocationSample>.broadcast();
  final StreamController<ActivitySnapshot> _activities =
      StreamController<ActivitySnapshot>.broadcast();
  final StreamController<TrackerStatus> _statuses =
      StreamController<TrackerStatus>.broadcast();
  bool _running = false;
  String? _trackId;
  LocationSample? _lastLocation;

  @override
  Stream<LocationSample> get locationStream => _locations.stream;
  @override
  Stream<ActivitySnapshot> get activityStream => _activities.stream;
  @override
  Stream<TrackerStatus> get statusStream => _statuses.stream;

  void emitLocation(LocationSample sample, {bool durablePending = false}) {
    _lastLocation = sample;
    if (durablePending) pending.add(sample);
    _locations.add(sample);
  }

  void emitActivity(ActivitySnapshot activity) => _activities.add(activity);

  /// Reports [status] as the phone would. One that says the current route's
  /// recording has ended, such as [TrackerLifecycle.interrupted], also ends
  /// it here: [isRunning] answers false from then on.
  void emitStatus(TrackerStatus status) {
    final ended = status.lifecycle == TrackerLifecycle.interrupted ||
        status.lifecycle == TrackerLifecycle.failed ||
        status.lifecycle == TrackerLifecycle.idle;
    if (ended && status.trackId == _trackId) _running = false;
    _statuses.add(status);
  }

  @override
  Future<void> initialize() async {
    _throwIfScheduled('initialize');
    calls.add(const FakeTrackingCall('initialize'));
  }

  @override
  Future<TrackingCapabilityReport> capabilities() async {
    calls.add(const FakeTrackingCall('capabilities'));
    return capabilityReport;
  }

  @override
  Future<TrackingPermissionState> permissions({bool request = false}) async {
    calls.add(FakeTrackingCall('permissions', <String, Object?>{
      'request': request,
    }));
    return permissionState;
  }

  @override
  Future<TrackingPermissionState> requestPermissionStep({
    required TrackingReadinessAction action,
    required int expectedReadinessRevision,
  }) async {
    calls.add(FakeTrackingCall('requestPermissionStep', <String, Object?>{
      'action': action.name,
      'expectedReadinessRevision': expectedReadinessRevision,
    }));
    return permissionState = onPermissionStep?.call(action) ?? permissionState;
  }

  @override
  Future<void> start({
    required String trackId,
    required TrackingConfig config,
  }) async {
    _throwIfScheduled('start');
    calls.add(FakeTrackingCall('start', <String, Object?>{'trackId': trackId}));
    _trackId = trackId;
    _running = true;
  }

  @override
  Future<void> pause({required String trackId}) async {
    _throwIfScheduled('pause');
    calls.add(FakeTrackingCall('pause', <String, Object?>{'trackId': trackId}));
    _running = false;
  }

  @override
  Future<void> resume({
    required String trackId,
    required TrackingConfig config,
  }) async {
    _throwIfScheduled('resume');
    calls
        .add(FakeTrackingCall('resume', <String, Object?>{'trackId': trackId}));
    _trackId = trackId;
    _running = true;
  }

  @override
  Future<void> stop({required String trackId, required String reason}) async {
    _throwIfScheduled('stop');
    calls.add(FakeTrackingCall('stop', <String, Object?>{
      'trackId': trackId,
      'reason': reason,
    }));
    _trackId = null;
    _running = false;
  }

  @override
  Future<void> updateConfig({
    required String trackId,
    required TrackingConfig config,
  }) async {
    _throwIfScheduled('updateConfig');
    calls.add(
      FakeTrackingCall('updateConfig', <String, Object?>{'trackId': trackId}),
    );
  }

  @override
  Future<bool> isRunning() async => _running;

  @override
  Future<TrackerStatus> runtimeState() async => TrackerStatus(
        lifecycle: _running ? TrackerLifecycle.tracking : TrackerLifecycle.idle,
        trackId: _trackId,
        stepCount: stepCount,
        captureGenerationId: stepCaptureGenerationId,
        stepCoverage: stepCoverage,
        stepFinal: stepFinal,
      );

  /// Steps the fake native counter reports in [runtimeState], with the
  /// capture generation they belong to; null reports no step counter.
  int? stepCount;
  String? stepCaptureGenerationId;

  /// The counter's coverage and the newest stopped generation's final count
  /// reported in [runtimeState].
  StepCoverage? stepCoverage;
  StepFinal? stepFinal;

  /// Entries returned by [stepCounterDiagnostics].
  final List<StepCounterDiagnostic> stepCounterDiagnosticEntries =
      <StepCounterDiagnostic>[];

  @override
  Future<List<StepCounterDiagnostic>> stepCounterDiagnostics() async =>
      List<StepCounterDiagnostic>.unmodifiable(stepCounterDiagnosticEntries);

  @override
  Future<LocationSample?> lastLocation() async => _lastLocation;

  @override
  Future<List<LocationSample>> pendingLocations() async =>
      List<LocationSample>.unmodifiable(pending);

  @override
  Future<void> acknowledgeLocations(Iterable<String> eventIds) async {
    _throwIfScheduled('acknowledgeLocations');
    final ids = eventIds.toSet();
    calls.add(FakeTrackingCall('acknowledgeLocations', <String, Object?>{
      'count': ids.length,
    }));
    pending.removeWhere((sample) => ids.contains(sample.eventId));
  }

  @override
  Future<int> clearNativeTrackData(String trackId) async {
    _throwIfScheduled('clearNativeTrackData');
    calls.add(FakeTrackingCall('clearNativeTrackData', <String, Object?>{
      'trackId': trackId,
    }));
    final before = pending.length;
    pending.removeWhere((sample) => sample.trackId == trackId);
    return before - pending.length;
  }

  @override
  Future<bool> openAppSettings() async {
    calls.add(const FakeTrackingCall('openAppSettings'));
    return true;
  }

  @override
  Future<NativeTrackingProtocol> protocolInfo() async => protocol;

  @override
  Future<void> dispose() async {
    calls.add(const FakeTrackingCall('dispose'));
    await _locations.close();
    await _activities.close();
    await _statuses.close();
  }

  void _throwIfScheduled(String method) {
    final failure = failures.remove(method);
    if (failure != null) throw failure;
  }
}

/// In-memory implementation of the normal host facade.
///
/// It is intentionally deterministic and supports the complete lifecycle used
/// by widget tests. Export data is represented by a fake path and route maps
/// contain the points injected through [emitPoint].
///
/// It has every feature an opened controller has (`tracking.summaries`,
/// `tracking.maps`, ...). What the package would measure is set by the test:
/// [setRouteSummary], [setTrackStops], [setHealthIssues], [setStorageUse] and
/// [setNotUploaded].
final class FakeTrackingController
    implements
        TrackingController,
        TrackingConfigurationController,
        TrackingSummaryController,
        TrackingMapController,
        TrackingStopController,
        TrackingExportController,
        TrackingManagedExportController,
        TrackingExportFilesController,
        TrackingPrivacyController,
        TrackingStorageController,
        TrackingDiagnosticsController,
        TrackingQualityController,
        TrackingGeometryController {
  FakeTrackingController({
    TrackingOwner owner = TrackingOwner.local,
    DateTime Function()? clock,
    TrackingReadiness? readiness,
  })  : _owner = owner,
        _clock = clock ?? DateTime.now,
        _readiness = readiness ?? _ready();

  TrackingOwner _owner;
  final DateTime Function() _clock;
  TrackingReadiness _readiness;
  final Map<String, Track> _tracks = <String, Track>{};
  final Map<String, List<TrackPoint>> _points = <String, List<TrackPoint>>{};

  /// The ID of every route, also a deleted one, in the order they started.
  final List<String> _started = <String>[];
  final List<FakeTrackingCall> calls = <FakeTrackingCall>[];
  final StreamController<TrackingSessionSnapshot> _sessions =
      StreamController<TrackingSessionSnapshot>.broadcast();
  final StreamController<TrackHistoryEvent> _history =
      StreamController<TrackHistoryEvent>.broadcast();
  ActivitySnapshot _activity = const ActivitySnapshot.unknown();
  TrackingSessionSnapshot? _snapshot;
  int _revision = 0;
  int _nextTrack = 1;
  bool _disposed = false;

  static TrackingReadiness _ready() => TrackingReadiness(
        revision: 1,
        permissions: FakeTrackerAdapter.fullyReadyPermissionState,
        capabilities: FakeTrackerAdapter.fullySupportedCapabilityReport,
        issues: const <TrackingReadinessIssue>[],
        nextAction: TrackingReadinessAction.none,
      );

  @override
  bool get isInitialized => !_disposed;
  @override
  TrackingOwner get currentOwner => _owner;
  @override
  TrackerStatus get currentStatus => currentSession.status;
  @override
  ActivitySnapshot get currentActivity => _activity;
  @override
  TrackingSessionSnapshot get currentSession => _snapshot ??= _buildSnapshot();
  @override
  bool get supportsPagedHistory => true;
  @override
  Stream<TrackHistoryEvent> get trackHistoryEvents => _history.stream;

  @override
  Stream<TrackingSessionSnapshot> get sessionStream =>
      Stream<TrackingSessionSnapshot>.multi(
        (controller) {
          controller.add(currentSession);
          final subscription = _sessions.stream.listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
          controller.onCancel = subscription.cancel;
        },
        isBroadcast: true,
      );

  @override
  Stream<TrackerStatus> get statusStream =>
      sessionStream.map((snapshot) => snapshot.status);
  @override
  Stream<ActivitySnapshot> get activityStream =>
      sessionStream.map((snapshot) => snapshot.activity);
  @override
  Stream<TrackPoint> get pointStream => _pointStream.stream;
  final StreamController<TrackPoint> _pointStream =
      StreamController<TrackPoint>.broadcast();

  @override
  Stream<Track?> watchCurrentTrack() =>
      sessionStream.map((snapshot) => snapshot.currentTrack);

  @override
  Future<void> initialize() async {}
  @override
  Future<TrackingCapabilityReport> capabilities() async =>
      _readiness.capabilities;
  @override
  Future<TrackingPermissionState> permissions({bool request = false}) async =>
      _readiness.permissions;
  @override
  Future<TrackingReadiness> checkReadiness() async {
    calls.add(const FakeTrackingCall('checkReadiness'));
    return _readiness;
  }

  /// The user's answers during setup: called with the step the app asked for,
  /// it returns the readiness afterwards. Without it, a request changes
  /// nothing, like a user who refuses.
  TrackingReadiness Function(TrackingReadinessAction step)? onSetupStep;

  void _answerSetupStep() {
    final answer = onSetupStep?.call(_readiness.nextAction);
    if (answer != null) setReadiness(answer);
  }

  @override
  Future<TrackingReadiness> requestNextPermission() async {
    calls.add(const FakeTrackingCall('requestNextPermission'));
    _answerSetupStep();
    return _readiness;
  }

  @override
  Future<TrackingReadiness> acknowledgeReadinessEducation(
      String issueCode) async {
    calls.add(FakeTrackingCall(
      'acknowledgeReadinessEducation',
      <String, Object?>{'issueCode': issueCode},
    ));
    _answerSetupStep();
    return _readiness;
  }

  void setReadiness(TrackingReadiness readiness) {
    _readiness = readiness;
    _publish();
  }

  void emitActivity(ActivitySnapshot activity) {
    _activity = activity;
    _publish();
  }

  String? _captureBlocker;
  DateTime? _captureBlockedSince;
  int _unsavedFixCount = 0;

  /// Makes the phone wait for [code], one of [CaptureBlocker]'s, while a
  /// route records, as when the user turns location off; null ends the wait.
  void setCaptureBlocker(String? code) {
    _captureBlocker = code;
    _captureBlockedSince = code == null ? null : _clock().toUtc();
    _publish();
  }

  /// Sets how many fixes recorded while the app was closed are still being
  /// stored ([TrackingSessionSnapshot.unsavedFixCount]).
  void setUnsavedFixCount(int count) {
    _unsavedFixCount = count;
    _publish();
  }

  /// Records a fix. One the route leaves out is not [accepted];
  /// [qualityFlags], from [TrackPointQualityFlag], say why, such as
  /// [TrackPointQualityFlag.duringStop] at a stop.
  TrackPoint emitPoint({
    required double latitude,
    required double longitude,
    bool accepted = true,
    int qualityFlags = TrackPointQualityFlag.none,
  }) {
    final track = _currentTrack;
    if (track == null || track.status != TrackStatus.active) {
      throw StateError('Start or resume a fake route before emitting points.');
    }
    final values = _points.putIfAbsent(track.id, () => <TrackPoint>[]);
    final now = _clock().toUtc();
    final point = TrackPoint(
      id: 'fake-point-${values.length + 1}',
      trackId: track.id,
      segmentId: track.currentSegmentId!,
      sequence: values.length + 1,
      latitude: latitude,
      longitude: longitude,
      capturedAt: now,
      persistedAt: now,
      activityType: _activity.type,
      activityConfidence: _activity.confidence,
      motionState: MotionState.moving,
      isMocked: false,
      mockDetectionAvailable: true,
      accepted: accepted,
      qualityFlags: qualityFlags,
    );
    values.add(point);
    _tracks[track.id] = _copyTrack(
      track,
      acceptedPointCount: track.acceptedPointCount + (accepted ? 1 : 0),
      rejectedPointCount: track.rejectedPointCount + (accepted ? 0 : 1),
      nextSequence: point.sequence + 1,
      lastPointAt: now,
    );
    _pointStream.add(point);
    _publish();
    return point;
  }

  /// Seeds a resumable interrupted route to simulate process restoration.
  Track seedInterruptedTrack({
    String trackId = 'fake-interrupted-track',
    String? routeId,
    TrackingConfig config = const TrackingConfig(),
  }) {
    final now = _clock().toUtc();
    final track = Track(
      id: trackId,
      userId: _owner.userId,
      organizationId: _owner.organizationId,
      routeId: routeId,
      status: TrackStatus.interrupted,
      startedAt: now.subtract(const Duration(minutes: 5)),
      pausedAt: now,
      totalDistanceMeters: 0,
      acceptedPointCount: 0,
      rejectedPointCount: 0,
      segmentCount: 1,
      nextSequence: 1,
      currentSegmentId: null,
      completionReason: 'process_terminated',
      config: config,
    );
    _tracks[trackId] = track;
    _points[trackId] = <TrackPoint>[];
    _started.add(trackId);
    calls.add(FakeTrackingCall(
      'seedInterruptedTrack',
      <String, Object?>{'trackId': trackId},
    ));
    _publish();
    return track;
  }

  @override
  Future<TrackStartResult> startNewTrack(TrackStartRequest request) async {
    _requireOwner(request.owner);
    _requireReady();
    if (_currentTrack != null) {
      throw const TrackingConflictException(
        code: 'active_track_conflict',
        message: 'A fake route is already active or resumable.',
      );
    }
    return _start(request);
  }

  void _requireReady() {
    if (_readiness.canStart) return;
    throw const TrackingNotReadyException(
      code: 'not_ready',
      message: 'Fake readiness blocks recording.',
    );
  }

  /// Starts a route; [routeId] continues an existing one's.
  TrackStartResult _start(TrackStartRequest request, {String? routeId}) {
    final now = _clock().toUtc();
    final id = request.requestedTrackId ?? 'fake-track-${_nextTrack++}';
    final track = Track(
      id: id,
      userId: _owner.userId,
      organizationId: _owner.organizationId,
      routeId: routeId ??
          (request.routeId == null
              ? null
              : createRouteId(request.routeId!, now)),
      status: TrackStatus.active,
      startedAt: now,
      totalDistanceMeters: 0,
      acceptedPointCount: 0,
      rejectedPointCount: 0,
      segmentCount: 1,
      nextSequence: 1,
      currentSegmentId: '$id-segment-1',
      config: request.config ?? const TrackingConfig(),
    );
    _tracks[id] = track;
    _points[id] = <TrackPoint>[];
    _started.add(id);
    calls.add(
        FakeTrackingCall('startNewTrack', <String, Object?>{'trackId': id}));
    _history.add(
        TrackHistoryEvent(kind: TrackHistoryChangeKind.created, trackId: id));
    _publish();
    return TrackStartResult(
      track: track,
      disposition: TrackStartDisposition.created,
      readiness: _readiness,
    );
  }

  @override
  Future<TrackStartResult> startOrRecoverTrack(
      TrackStartRequest request) async {
    _requireOwner(request.owner);
    final current = _currentTrack;
    return current == null ? startNewTrack(request) : _resume(current);
  }

  @override
  Future<TrackStartResult> resumeCurrentTrack() async {
    _requireReady();
    final track = _currentTrack;
    if (track == null) {
      throw const TrackingConflictException(
        code: 'no_resumable_track',
        message: 'There is no resumable fake route.',
      );
    }
    return _resume(track);
  }

  /// Goes on with the open route [track].
  TrackStartResult _resume(Track track) {
    _requireReady();
    if (track.status == TrackStatus.active) {
      return TrackStartResult(
        track: track,
        disposition: TrackStartDisposition.reusedActive,
        readiness: _readiness,
      );
    }
    final updated = _copyTrack(
      track,
      status: TrackStatus.active,
      resumedAt: _clock().toUtc(),
      currentSegmentId: '${track.id}-segment-${track.segmentCount + 1}',
      segmentCount: track.segmentCount + 1,
    );
    _tracks[track.id] = updated;
    calls.add(
        FakeTrackingCall('resume', <String, Object?>{'trackId': track.id}));
    _publish();
    _announceUpdate(track.id);
    return TrackStartResult(
      track: updated,
      disposition: track.status == TrackStatus.interrupted
          ? TrackStartDisposition.resumedInterrupted
          : TrackStartDisposition.resumedPaused,
      readiness: _readiness,
    );
  }

  void _announceUpdate(String trackId) => _history.add(
        TrackHistoryEvent(
          kind: TrackHistoryChangeKind.updated,
          trackId: trackId,
        ),
      );

  @override
  Future<TrackLifecycleResult> pauseCurrentTrack({
    String reason = 'user_paused',
  }) async {
    final track = _requireCurrent();
    final updated = _copyTrack(
      track,
      status: TrackStatus.paused,
      pausedAt: _clock().toUtc(),
      currentSegmentId: null,
      clearCurrentSegment: true,
    );
    _tracks[track.id] = updated;
    calls
        .add(FakeTrackingCall('pause', <String, Object?>{'trackId': track.id}));
    _publish();
    _announceUpdate(track.id);
    return TrackLifecycleResult(track: updated, status: currentStatus);
  }

  @override
  Future<TrackLifecycleResult> completeCurrentTrack({
    String reason = 'user_completed',
  }) async =>
      _complete(_requireCurrent(), reason);

  TrackLifecycleResult _complete(Track track, String reason) {
    final updated = _copyTrack(
      track,
      status: TrackStatus.completed,
      endedAt: _clock().toUtc(),
      completionReason: reason,
      currentSegmentId: null,
      clearCurrentSegment: true,
    );
    _tracks[track.id] = updated;
    calls.add(
        FakeTrackingCall('complete', <String, Object?>{'trackId': track.id}));
    _publish();
    _announceUpdate(track.id);
    return TrackLifecycleResult(track: updated, status: currentStatus);
  }

  @override
  Future<OwnerSwitchResult> switchOwner(
    TrackingOwner next, {
    OwnerSwitchPolicy policy = OwnerSwitchPolicy.rejectIfResumable,
  }) async {
    final previous = _owner;
    if (_currentTrack?.status == TrackStatus.active) {
      if (policy != OwnerSwitchPolicy.pauseAndPreserveCurrent) {
        throw const TrackingConflictException(
          code: 'active_track_conflict',
          message: 'Pause the fake route before switching owner.',
        );
      }
      await pauseCurrentTrack(reason: 'owner_switched');
    }
    _owner = next;
    _publish();
    return OwnerSwitchResult(previous: previous, current: next);
  }

  @override
  Future<OwnerConflictResolutionResult> resolveOwnerConflict(
    OwnerConflictResolutionRequest request,
  ) async {
    if (!request.confirmed) {
      throw const TrackingOwnershipException(
        code: 'owner_conflict_resolution_not_confirmed',
        message: 'Fake owner-conflict resolution requires confirmation.',
      );
    }
    return const OwnerConflictResolutionResult(
      disposition: OwnerConflictResolutionDisposition.alreadyResolved,
    );
  }

  @override
  Future<String> startTrack({
    required String userId,
    required String organizationId,
    String? routeId,
    String? requestedTrackId,
    TrackingConfig? config,
  }) async {
    final owner = TrackingOwner(userId: userId, organizationId: organizationId);
    _requireOwner(owner, orNone: false);
    return (await startOrRecoverTrack(TrackStartRequest(
      owner: owner,
      routeId: routeId,
      requestedTrackId: requestedTrackId,
      config: config,
    )))
        .trackId;
  }

  @override
  Future<void> pauseTrack(
      {String? trackId,
      String reason = 'user_paused',
      String? operationId}) async {
    _requireTrack(trackId);
    await pauseCurrentTrack(reason: reason);
  }

  @override
  Future<void> resumeTrack(String trackId) async {
    _requireTrack(trackId);
    await resumeCurrentTrack();
  }

  @override
  Future<void> completeTrack(
      {String? trackId,
      String reason = 'user_completed',
      String? operationId}) async {
    _requireTrack(trackId);
    await completeCurrentTrack(reason: reason);
  }

  @override
  Future<Track?> getTrack(String trackId) async {
    final track = _tracks[trackId];
    return track != null && _owner.owns(track) ? track : null;
  }

  @override
  Future<TrackPage> listTrackPage(TrackQuery query) async {
    RangeError.checkValueInInterval(query.limit, 1, 200, 'limit');
    final (items, next) = _page(
      _tracks.values.where((track) =>
          _owner.owns(track) &&
          (query.statuses.isEmpty || query.statuses.contains(track.status)) &&
          !(query.startedAfter?.isAfter(track.startedAt) ?? false) &&
          (query.startedBefore?.isAfter(track.startedAt) ?? true) &&
          (query.routeId ?? track.routeId) == track.routeId &&
          (query.userId ?? track.userId) == track.userId &&
          (query.organizationId ?? track.organizationId) ==
              track.organizationId),
      (track) => (track.startedAt, track.id),
      limit: query.limit,
      cursor: query.cursor,
    );
    return TrackPage(items: items, hasMore: next != null, nextCursor: next);
  }

  /// The first [limit] of [items] after [cursor], newest first, and the
  /// cursor of the rest. [keyOf] is when an item started and its route.
  (List<T>, String?) _page<T>(
    Iterable<T> items,
    (DateTime, String) Function(T item) keyOf, {
    required int limit,
    String? cursor,
  }) {
    // Sorts like the start time, and the order of starts at the same time.
    String place(T item) {
      final (startedAt, trackId) = keyOf(item);
      return '${'${startedAt.microsecondsSinceEpoch}'.padLeft(20, '0')}:'
          '${'${_started.indexOf(trackId)}'.padLeft(9, '0')}';
    }

    final rest = <(String, T)>[
      for (final item in items)
        if (cursor == null || place(item).compareTo(cursor) < 0)
          (place(item), item),
    ]..sort((a, b) => b.$1.compareTo(a.$1));
    return (
      List<T>.unmodifiable(rest.take(limit).map((entry) => entry.$2)),
      rest.length > limit ? rest[limit - 1].$1 : null,
    );
  }

  @override
  Future<TrackBundle> loadTrackBundle(String trackId) async {
    final track = await getTrack(trackId);
    if (track == null) throw StateError('Unknown fake route.');
    final points = List<TrackPoint>.unmodifiable(_points[trackId] ?? const []);
    final segments = <TrackSegmentWithPoints>[];
    for (var number = 1; number <= track.segmentCount; number += 1) {
      final id = '${track.id}-segment-$number';
      final segmentPoints = points
          .where((point) => point.segmentId == id)
          .toList(growable: false);
      segments.add(TrackSegmentWithPoints(
        segment: TrackSegment(
          id: id,
          trackId: track.id,
          segmentNumber: number,
          status: track.status == TrackStatus.completed
              ? TrackSegmentStatus.completed
              : number == track.segmentCount &&
                      track.status == TrackStatus.active
                  ? TrackSegmentStatus.active
                  : TrackSegmentStatus.paused,
          startedAt: segmentPoints.isEmpty
              ? track.startedAt
              : segmentPoints.first.capturedAt,
          endedAt: track.status == TrackStatus.completed ? track.endedAt : null,
          distanceMeters: 0,
          acceptedPointCount:
              segmentPoints.where((point) => point.accepted).length,
        ),
        points: List<TrackPoint>.unmodifiable(segmentPoints),
      ));
    }
    return TrackBundle(
      track: track,
      segments: segments,
    );
  }

  @override
  Future<TrackExportResult> exportTrack({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  }) async {
    final track = await _requireOwned(trackId);
    _requireExportable(track, options);
    final extension = switch (format) {
      TrackExportFormat.geoJson => 'geojson',
      TrackExportFormat.kml => 'kml',
      TrackExportFormat.gpx => 'gpx',
    };
    final name = fileName ?? '${track.routeId ?? track.id}.$extension';
    calls.add(
        FakeTrackingCall('exportTrack', <String, Object?>{'trackId': trackId}));
    return TrackExportResult(
      trackId: trackId,
      format: format,
      fileName: name,
      mimeType: 'application/octet-stream',
      path: '/fake/$name',
      pointCount: _points[trackId]?.length ?? 0,
      segmentCount: track.segmentCount,
    );
  }

  @override
  Future<void> deleteTrack(String trackId) async {
    final track = await getTrack(trackId);
    if (track == null) throw StateError('Unknown fake route.');
    if (!track.isTerminal) throw StateError('Complete the fake route first.');
    _erase(trackId);
    _history.add(TrackHistoryEvent(
        kind: TrackHistoryChangeKind.deleted, trackId: trackId));
    _publish();
  }

  @override
  Future<TrackingSettingsResult> openSettings(
    TrackingSettingsDestination destination,
  ) async {
    calls.add(
      FakeTrackingCall(
        'openSettings',
        <String, Object?>{'destination': destination.name},
      ),
    );
    return TrackingSettingsResult(
      destination: destination,
      supported: true,
      opened: true,
    );
  }

  @override
  Future<TrackingConfigurationUpdateResult> updateTrackingConfig(
    TrackingConfig config,
  ) async {
    config.validate(context: 'Fake runtime TrackingConfig');
    final track = _requireCurrent();
    if (track.status != TrackStatus.active) {
      throw StateError('A fake route must be active to update configuration.');
    }
    final updated = Track(
      id: track.id,
      userId: track.userId,
      organizationId: track.organizationId,
      routeId: track.routeId,
      status: track.status,
      startedAt: track.startedAt,
      pausedAt: track.pausedAt,
      resumedAt: track.resumedAt,
      endedAt: track.endedAt,
      totalDistanceMeters: track.totalDistanceMeters,
      acceptedPointCount: track.acceptedPointCount,
      rejectedPointCount: track.rejectedPointCount,
      segmentCount: track.segmentCount,
      nextSequence: track.nextSequence,
      currentSegmentId: track.currentSegmentId,
      lastPointAt: track.lastPointAt,
      completionReason: track.completionReason,
      config: config,
    );
    _tracks[track.id] = updated;
    final now = _clock().toUtc();
    final epoch = TrackingConfigurationEpoch(
      id: 'fake-epoch-${track.id}-${track.nextSequence}',
      trackId: track.id,
      epochNumber: track.segmentCount + 1,
      resolvedConfig: config,
      presetDefinitionVersion: TrackingPolicyVersions.presetDefinition,
      qualityPolicyVersion: TrackingPolicyVersions.qualityPolicy,
      createdAt: now,
      activationSequence: track.nextSequence,
      activatedAt: now,
    );
    calls.add(FakeTrackingCall(
      'updateTrackingConfig',
      <String, Object?>{'trackId': track.id},
    ));
    _publish();
    return TrackingConfigurationUpdateResult(
      trackId: track.id,
      epoch: epoch,
      resumedCapture: true,
    );
  }

  /// The route that records, else the one paused or interrupted last.
  Track? get _currentTrack {
    final own = _tracks.values.where(_owner.owns);
    final resting = own.where((track) => track.isResumable).toList()
      ..sort((a, b) => a.pausedAt!.compareTo(b.pausedAt!));
    return own
            .where((track) => track.status == TrackStatus.active)
            .firstOrNull ??
        resting.lastOrNull;
  }

  Track _requireCurrent() {
    final track = _currentTrack;
    if (track == null) throw StateError('There is no current fake route.');
    return track;
  }

  void _requireTrack(String? trackId) {
    if (trackId != null && _currentTrack?.id != trackId) {
      throw StateError('The fake route is not current.');
    }
    _requireCurrent();
  }

  /// As the real controller: a request without an owner ([orNone]) carries
  /// [TrackingOwner.local] and means its own.
  void _requireOwner(TrackingOwner owner, {bool orNone = true}) {
    bool same(TrackingOwner other) =>
        owner.userId == other.userId &&
        owner.organizationId == other.organizationId;
    if (same(_owner) || orNone && same(TrackingOwner.local)) return;
    throw const TrackingOwnershipException(
      code: 'owner_scope_conflict',
      message: 'The fake request owner does not match the bound owner.',
    );
  }

  TrackingSessionSnapshot _buildSnapshot() {
    final track = _currentTrack;
    final lifecycle = switch (track?.status) {
      TrackStatus.active => TrackerLifecycle.tracking,
      TrackStatus.paused => TrackerLifecycle.paused,
      TrackStatus.interrupted => TrackerLifecycle.interrupted,
      _ => TrackerLifecycle.idle,
    };
    final recording = lifecycle == TrackerLifecycle.tracking;
    final status = TrackerStatus(
      lifecycle: lifecycle,
      trackId: track?.id,
      captureBlocker: recording ? _captureBlocker : null,
      captureBlockedSince: recording ? _captureBlockedSince : null,
    );
    final points = _points[track?.id] ?? const <TrackPoint>[];
    final trip = _tripShownWith(track);
    return TrackingSessionSnapshot(
      revision: ++_revision,
      observedAt: _clock().toUtc(),
      status: status,
      currentTrack: track,
      currentTrip: trip,
      activity: _activity,
      lastPoint: points.lastOrNull,
      lastAcceptedAt: points.reversed
          .where((point) => point.accepted)
          .firstOrNull
          ?.capturedAt,
      unsavedFixCount: _unsavedFixCount,
      readiness: _readiness,
      allowedActions: TrackingLifecycleActions.fromState(
        status: status,
        currentTrack: track,
        currentTrip: trip,
        readiness: _readiness,
      ),
    );
  }

  /// The Trip of the session whose current route is [track].
  CurrentTrip? _tripShownWith(Track? track) => null;

  void _publish() {
    _snapshot = _buildSnapshot();
    if (!_sessions.isClosed) _sessions.add(_snapshot!);
  }

  static Track _copyTrack(
    Track source, {
    TrackStatus? status,
    DateTime? pausedAt,
    DateTime? resumedAt,
    DateTime? endedAt,
    int? acceptedPointCount,
    int? rejectedPointCount,
    int? segmentCount,
    int? nextSequence,
    String? currentSegmentId,
    bool clearCurrentSegment = false,
    DateTime? lastPointAt,
    String? completionReason,
    String? terminalReasonCode,
  }) =>
      Track(
        id: source.id,
        userId: source.userId,
        organizationId: source.organizationId,
        routeId: source.routeId,
        status: status ?? source.status,
        startedAt: source.startedAt,
        pausedAt: pausedAt ?? source.pausedAt,
        resumedAt: resumedAt ?? source.resumedAt,
        endedAt: endedAt ?? source.endedAt,
        totalDistanceMeters: source.totalDistanceMeters,
        acceptedPointCount: acceptedPointCount ?? source.acceptedPointCount,
        rejectedPointCount: rejectedPointCount ?? source.rejectedPointCount,
        segmentCount: segmentCount ?? source.segmentCount,
        nextSequence: nextSequence ?? source.nextSequence,
        currentSegmentId: clearCurrentSegment
            ? null
            : (currentSegmentId ?? source.currentSegmentId),
        lastPointAt: lastPointAt ?? source.lastPointAt,
        completionReason: completionReason ?? source.completionReason,
        terminalReasonCode: terminalReasonCode ?? source.terminalReasonCode,
        sessionControlToken: source.sessionControlToken,
        config: source.config,
      );

  final Map<String, RouteSummary> _summaries = <String, RouteSummary>{};
  final Map<String, List<TrackStop>> _stops = <String, List<TrackStop>>{};
  final Map<String, List<DerivedGeometryRun>> _runs =
      <String, List<DerivedGeometryRun>>{};
  final Map<String, ManagedTrackExport> _exports =
      <String, ManagedTrackExport>{};
  final StreamController<TrackingHealthSnapshot> _health =
      StreamController<TrackingHealthSnapshot>.broadcast();
  List<TrackingHealthIssue> _healthIssues = const <TrackingHealthIssue>[];
  int _nextOperation = 1;

  /// Answers [batteryOptimizationState].
  BatteryOptimizationState batteryOptimization =
      const BatteryOptimizationState.unsupported();

  /// Sets what [routeSummary] returns for its route, such as a distance,
  /// stops and steps to show in a list. Without it the summary holds what
  /// the emitted points give, with a distance of 0.
  void setRouteSummary(RouteSummary summary) {
    _summaries[summary.trackId] = summary;
    _announceUpdate(summary.trackId);
  }

  /// Sets the stops of [trackId], for lists and maps.
  void setTrackStops(String trackId, Iterable<TrackStop> stops) {
    _stops[trackId] = List<TrackStop>.unmodifiable(stops);
    _announceUpdate(trackId);
  }

  /// Sets the problems [currentHealth] reports.
  void setHealthIssues(Iterable<TrackingHealthIssue> issues) {
    _healthIssues = List<TrackingHealthIssue>.unmodifiable(issues);
    if (!_health.isClosed) _health.add(currentHealth);
  }

  /// The owner's route [trackId]. The real client answers with one of two
  /// codes for an unknown one, depending on the feature.
  Future<Track> _requireOwned(
    String trackId, {
    String code = 'owner_scope_conflict',
  }) async =>
      await getTrack(trackId) ??
      (throw TrackingOwnershipException(
        code: code,
        message: 'The route is not available in the current owner scope.',
      ));

  static const _notFound = 'track_not_found_in_owner_scope';

  /// Refuses an unfinished route, unless [options] ask for a snapshot.
  void _requireExportable(Track track, TrackExportOptions options) {
    if (track.status == TrackStatus.completed ||
        options.allowIncompleteTrackSnapshot) {
      return;
    }
    throw TrackingStorageException(
      code: 'export_track_incomplete',
      message: 'Only completed routes can be exported by default.',
      trackId: track.id,
    );
  }

  @override
  Future<RouteSummary> routeSummary(String trackId) async =>
      _summaryOf(await _requireOwned(trackId));

  RouteSummary _summaryOf(Track track) {
    final set = _summaries[track.id];
    if (set != null) return set;
    final accepted = <TrackPoint>[
      for (final point in _points[track.id] ?? const <TrackPoint>[])
        if (point.accepted) point,
    ];
    final stops = _stops[track.id] ?? const <TrackStop>[];
    final until = track.endedAt ?? track.lastPointAt ?? track.startedAt;
    final recording = until.difference(track.startedAt);
    final stopped = stops.fold(
      Duration.zero,
      (sum, stop) => sum + stop.duration,
    );
    return RouteSummary(
      trackId: track.id,
      startedAt: track.startedAt,
      endedAt: track.endedAt,
      firstFixAt: accepted.firstOrNull?.capturedAt,
      lastFixAt: accepted.lastOrNull?.capturedAt,
      distanceMeters: track.totalDistanceMeters,
      acceptedPointCount: track.acceptedPointCount,
      rejectedPointCount: track.rejectedPointCount,
      segmentCount: track.segmentCount,
      recording: recording,
      moving: recording > stopped ? recording - stopped : Duration.zero,
      stopped: stopped,
      stopCount: stops.length,
      qualityEventCount: 0,
      visibleGapCount: 0,
      stopEvidenceRunCount: 0,
      stopsSource: TrackStopSource.recorded,
      updatedAt: until,
    );
  }

  static Never _noTrip([String code = 'owner_scope_conflict']) =>
      throw TrackingOwnershipException(
        code: code,
        message: 'The Trip is not available in this owner scope.',
      );

  @override
  Future<TripSummary> tripSummary(String tripId) async => _noTrip();

  @override
  Future<DerivedGeometryRun> currentCleanedGeometry(String trackId) =>
      deriveGeometry(
        trackId,
        request: const DerivedGeometryRequest(
          name: 'cleaned',
          algorithm: DerivedGeometryAlgorithm.stopAwareRouteCleaning,
          algorithmVersion:
              DerivedGeometryAlgorithm.stopAwareRouteCleaningVersion,
        ),
      );

  static void _checkCancelled(bool Function()? isCancelled) {
    if (!(isCancelled?.call() ?? false)) return;
    throw const TrackingException(
      code: 'route_map_cancelled',
      message: 'The route map load was cancelled.',
    );
  }

  /// The views the real client offers: a cleaned one once a route has ended.
  /// Both draw the emitted points here.
  static List<RouteGeometryView> _viewsOf(Iterable<Track> tracks) =>
      <RouteGeometryView>[
        if (tracks.any((track) => track.isTerminal)) RouteGeometryView.cleaned,
        RouteGeometryView.raw,
      ];

  @override
  Future<RouteMap> loadTrackMap(
    String trackId, {
    RouteGeometryView? view,
    RouteGeometryContinuity continuity =
        RouteGeometryContinuity.mergeAutomaticCallbackGaps,
    bool Function()? isCancelled,
  }) async {
    _checkCancelled(isCancelled);
    final track = await _requireOwned(trackId);
    final views = _viewsOf(<Track>[track]);
    return RouteMap(
      geometry:
          await assembleTrackRouteGeometry(trackId, continuity: continuity),
      view: views.contains(view) ? view! : views.first,
      views: views,
      stops: _stops[trackId] ?? const <TrackStop>[],
      routeSummary: _summaryOf(track),
    );
  }

  @override
  Future<RouteMap> loadTripMap(
    String tripId, {
    RouteGeometryView? view,
    RouteGeometryContinuity? continuity,
    bool Function()? isCancelled,
  }) async {
    _checkCancelled(isCancelled);
    return _noTrip();
  }

  @override
  Future<List<TrackStop>> listTrackStops(String trackId) async {
    await _requireOwned(trackId);
    return _stops[trackId] ?? const <TrackStop>[];
  }

  @override
  Future<List<TrackStop>> listTripStops(String tripId) async => _noTrip();

  @override
  Future<TrackExportOperation> exportTrackV2(TrackExportRequest request) async {
    try {
      _requireExportable(
        await _requireOwned(request.trackId, code: _notFound),
        request.options,
      );
    } on TrackingException catch (error) {
      // Like the real client: what goes wrong is in the operation's result.
      return _FakeExportOperation.failed(error);
    }
    final exported = await exportTrack(
      trackId: request.trackId,
      format: request.format,
      options: request.options,
      fileName: request.fileName,
    );
    final export = ManagedTrackExport(
      id: 'fake-export-${_nextOperation++}',
      trackId: request.trackId,
      format: request.format,
      state: 'committed',
      destination: TrackExportDestination(
        displayName: exported.fileName,
        mimeType: exported.mimeType,
        localFilePath: exported.path,
        displayPath: exported.path,
        userVisible: true,
      ),
      createdAt: _clock().toUtc(),
    );
    _exports[export.id] = export;
    return _FakeExportOperation(
      TrackExportResultV2(
        managedExportId: export.id,
        trackId: export.trackId,
        format: export.format,
        destination: export.destination!,
        byteLength: exported.pointCount,
        pointCount: exported.pointCount,
        segmentCount: exported.segmentCount,
      ),
    );
  }

  @override
  Future<PreparedTrackShareFile> prepareExportForSharing(
    TrackExportResultV2 result,
  ) async {
    await _requireOwned(result.trackId, code: _notFound);
    if (_exports[result.managedExportId]?.state != 'committed') {
      throw const TrackingExportException(
        code: 'managed_export_not_found',
        message: 'The export is not present in the current owner inventory.',
      );
    }
    calls.add(FakeTrackingCall(
      'prepareExportForSharing',
      <String, Object?>{'exportId': result.managedExportId},
    ));
    return _FakeShareFile.of(
      result.destination.displayName,
      result.destination.mimeType,
    );
  }

  @override
  Future<PreparedTrackShareFile> prepareTrackForSharing({
    required String trackId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
  }) async {
    await _requireOwned(trackId);
    final result = await exportTrack(
      trackId: trackId,
      format: format,
      options: options,
      fileName: fileName,
    );
    return _FakeShareFile.of(result.fileName, result.mimeType);
  }

  @override
  Future<PreparedTrackShareFile> prepareTripForSharing({
    required String tripId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    MultiDayRoutePresentation? routePresentationOverride,
  }) async =>
      _noTrip();

  @override
  Future<void> deleteExport(TrackExportResult result) async {
    await _requireNotForeign(result.trackId);
    calls.add(
      FakeTrackingCall(
        'deleteExport',
        <String, Object?>{'trackId': result.trackId},
      ),
    );
  }

  /// Refuses a route of another account; one that is gone is fine.
  Future<void> _requireNotForeign(String trackId) async {
    if (_tracks.containsKey(trackId)) await _requireOwned(trackId);
  }

  @override
  Future<void> deleteTripExport(TripExportResult result) async {
    await _requireNotForeign(result.tripId);
    calls.add(
      FakeTrackingCall(
        'deleteTripExport',
        <String, Object?>{'tripId': result.tripId},
      ),
    );
  }

  @override
  Future<List<ManagedTrackExport>> listManagedExports(String trackId) async {
    await _requireOwned(trackId, code: _notFound);
    return List<ManagedTrackExport>.unmodifiable(
      _exports.values.where((export) => export.trackId == trackId),
    );
  }

  @override
  Future<ManagedExportDeletionReport> deleteManagedExport(
    String exportId,
  ) async {
    final export = _exports[exportId];
    if (export == null || await getTrack(export.trackId) == null) {
      throw const TrackingOwnershipException(
        code: 'managed_export_not_found_in_owner_scope',
        message: 'The export is not available in this owner scope.',
      );
    }
    final deleted = export.state == 'deleted';
    if (!deleted) {
      _exports[exportId] = ManagedTrackExport(
        id: export.id,
        trackId: export.trackId,
        format: export.format,
        state: 'deleted',
        destination: export.destination,
        createdAt: export.createdAt,
        deletedAt: _clock().toUtc(),
      );
    }
    return ManagedExportDeletionReport(
      exportId: exportId,
      status: deleted ? 'already_deleted' : 'deleted',
      artifactRemoved: !deleted,
    );
  }

  @override
  TrackingPrivacyActions privacyActionsFor(Track? selectedTrack) {
    final owned = selectedTrack != null && _owner.owns(selectedTrack);
    return TrackingPrivacyActions(
      canAbortCurrent: owned && !selectedTrack.isTerminal,
      canDeleteSelected: owned && selectedTrack.isTerminal,
      canEraseSelected: owned,
    );
  }

  static List<TrackArtifactActionResult> _artifacts(String routeStatus) =>
      <TrackArtifactActionResult>[
        TrackArtifactActionResult(
          artifact: TrackArtifactKinds.canonicalRoute,
          status: routeStatus,
        ),
        const TrackArtifactActionResult(
          artifact: TrackArtifactKinds.nativeJournal,
          status: TrackArtifactActionStatuses.removed,
        ),
      ];

  @override
  Future<TrackTerminalActionReport> abortCurrentTrack(
    AbortTrackRequest request,
  ) async {
    final track = _currentTrack;
    if (track == null) {
      throw const TrackingConflictException(
        code: 'no_abortable_track',
        message: 'There is no current route to abort.',
      );
    }
    _tracks[track.id] = _copyTrack(
      track,
      status: TrackStatus.failed,
      endedAt: _clock().toUtc(),
      completionReason: request.reason,
      terminalReasonCode: 'cancelled_by_host',
      clearCurrentSegment: true,
    );
    calls
        .add(FakeTrackingCall('abort', <String, Object?>{'trackId': track.id}));
    _publish();
    _announceUpdate(track.id);
    return TrackTerminalActionReport(
      operationId: request.operationId ?? 'fake-operation-${_nextOperation++}',
      status: 'completed',
      artifacts: _artifacts(TrackArtifactActionStatuses.retained),
    );
  }

  static void _requireConfirmed(bool confirmed) {
    if (confirmed) return;
    throw const TrackingConflictException(
      code: 'destructive_action_not_confirmed',
      message: 'Deleting a route requires explicit confirmation.',
    );
  }

  @override
  Future<TrackDeletionReport> deleteRecordedTrack(
    DeleteTrackRequest request,
  ) async {
    _requireConfirmed(request.confirmed);
    final track = await _requireOwned(request.trackId, code: _notFound);
    if (!track.isTerminal) {
      throw TrackingConflictException(
        code: 'track_not_deletable',
        message: 'Only a terminal route can be deleted.',
        trackId: track.id,
      );
    }
    if (!request.deleteManagedExports &&
        _exports.values.any((export) =>
            export.trackId == track.id && export.state == 'committed')) {
      throw const TrackingConflictException(
        code: 'managed_exports_require_explicit_cleanup',
        message: 'This route has managed exports; choose whether to delete '
            'them.',
      );
    }
    await deleteTrack(track.id);
    return TrackDeletionReport(
      operationId: request.operationId ?? 'fake-operation-${_nextOperation++}',
      status: 'completed',
      artifacts: _artifacts(TrackArtifactActionStatuses.removed),
    );
  }

  @override
  Future<TrackErasureReport> eraseTrackEverywhere(
    EraseTrackRequest request,
  ) async {
    _requireConfirmed(request.confirmed);
    final track = await _requireOwned(request.trackId, code: _notFound);
    _erase(track.id);
    calls
        .add(FakeTrackingCall('erase', <String, Object?>{'trackId': track.id}));
    _history.add(TrackHistoryEvent(
        kind: TrackHistoryChangeKind.deleted, trackId: track.id));
    _publish();
    return TrackErasureReport(
      operationId: request.operationId ?? 'fake-operation-${_nextOperation++}',
      status: 'completed',
      artifacts: <TrackArtifactActionResult>[
        ..._artifacts(TrackArtifactActionStatuses.removed),
        const TrackArtifactActionResult(
          artifact: TrackArtifactKinds.externalCopies,
          status: TrackArtifactActionStatuses.unmanaged,
        ),
      ],
    );
  }

  RouteStorageUse _storageUse =
      const RouteStorageUse(databaseBytes: 0, damagedCopyBytes: 0);
  final Set<String> _notUploaded = <String>{};

  /// Sets the answer of [storageUse].
  void setStorageUse(RouteStorageUse use) => _storageUse = use;

  /// Sets whether [trackId] still waits for its upload, so that
  /// [deleteRoutesBefore] keeps it.
  void setNotUploaded(String trackId, {bool waiting = true}) =>
      waiting ? _notUploaded.add(trackId) : _notUploaded.remove(trackId);

  @override
  Future<RouteStorageUse> storageUse() async => _storageUse;

  @override
  Future<RouteCleanup> previewRoutesBefore(DateTime date) async => RouteCleanup(
        before: date,
        deleted: false,
        items: _cleanupItems(date),
      );

  @override
  Future<RouteCleanup> deleteRoutesBefore(
    DateTime date, {
    bool confirmed = false,
  }) async {
    _requireConfirmed(confirmed);
    final cleanup =
        RouteCleanup(before: date, deleted: true, items: _cleanupItems(date));
    calls.add(FakeTrackingCall('deleteRoutesBefore', <String, Object?>{
      'date': date,
    }));
    if (cleanup.routes.isNotEmpty) {
      cleanup.routes.expand((item) => item.trackIds).forEach(_erase);
      _history
          .add(const TrackHistoryEvent(kind: TrackHistoryChangeKind.deleted));
      _publish();
    }
    return cleanup;
  }

  @override
  Future<TrackErasureReport> eraseEverything({bool confirmed = false}) async {
    _requireConfirmed(confirmed);
    calls.add(const FakeTrackingCall('eraseEverything'));
    final owned = <String>[
      for (final track in _tracks.values)
        if (_owner.owns(track)) track.id,
    ];
    owned.forEach(_erase);
    _history.add(const TrackHistoryEvent(kind: TrackHistoryChangeKind.deleted));
    _publish();
    return TrackErasureReport(
      operationId: 'fake-operation-${_nextOperation++}',
      status: 'completed',
      artifacts: <TrackArtifactActionResult>[
        for (final artifact in const <String>[
          TrackArtifactKinds.canonicalRoute,
          TrackArtifactKinds.nativeJournal,
          TrackArtifactKinds.uploadOutbox,
          TrackArtifactKinds.managedExport,
          TrackArtifactKinds.damagedCopy,
        ])
          TrackArtifactActionResult(
            artifact: artifact,
            status: TrackArtifactActionStatuses.removed,
          ),
        const TrackArtifactActionResult(
          artifact: TrackArtifactKinds.externalCopies,
          status: TrackArtifactActionStatuses.unmanaged,
        ),
      ],
    );
  }

  Iterable<_FakeTrip> get _storedTrips =>
      _tracks.keys.map((trackId) => _FakeTrip(trackId));

  List<RouteCleanupItem> _cleanupItems(DateTime date) {
    final items = <RouteCleanupItem>[];
    for (final fake in _storedTrips) {
      final last = _tracks[fake.legs.last]!;
      if (!_owner.owns(last)) continue;
      final trip = _tripOf(fake);
      final ended = trip.status == TripStatus.completed ||
          trip.status == TripStatus.failed;
      final until = ended ? last.endedAt ?? trip.updatedAt : trip.startedAt;
      if (!until.isBefore(date)) continue;
      items.add(
        RouteCleanupItem(
          trip: trip,
          trackIds: fake.legs,
          keptBecause: !ended
              ? RouteKeptReasons.notEnded
              : _exports.values.any((export) =>
                      fake.legs.contains(export.trackId) &&
                      export.state == 'committed')
                  ? RouteKeptReasons.hasExports
                  : fake.legs.any(_notUploaded.contains)
                      ? RouteKeptReasons.notUploaded
                      : null,
        ),
      );
    }
    return items..sort((a, b) => a.trip.startedAt.compareTo(b.trip.startedAt));
  }

  TripStatus _statusOf(_FakeTrip trip) =>
      switch (_tracks[trip.legs.last]!.status) {
        TrackStatus.completed =>
          trip.dayEnded ? TripStatus.suspended : TripStatus.completed,
        // Aborting a day keeps the Trip and its earlier days.
        TrackStatus.failed => trip.legs.length == 1
            ? TripStatus.failed
            : trip.completed
                ? TripStatus.completed
                : TripStatus.suspended,
        TrackStatus.paused || TrackStatus.interrupted => TripStatus.suspended,
        _ => TripStatus.active,
      };

  Trip _tripOf(_FakeTrip trip) {
    final legs = <Track>[for (final id in trip.legs) _tracks[id]!];
    final last = legs.last;
    final status = _statusOf(trip);
    return Trip(
      id: trip.id,
      organizationId: last.organizationId,
      userId: last.userId,
      routeId: last.routeId,
      status: status,
      startedAt: legs.first.startedAt,
      suspendedAt:
          status == TripStatus.suspended ? last.endedAt ?? last.pausedAt : null,
      endedAt: status == TripStatus.completed ? last.endedAt : null,
      currentLegTrackId: last.id,
      legCount: legs.length,
      acceptedPointCount:
          legs.fold(0, (sum, leg) => sum + leg.acceptedPointCount),
      rejectedPointCount:
          legs.fold(0, (sum, leg) => sum + leg.rejectedPointCount),
      measuredDistanceMeters:
          legs.fold(0, (sum, leg) => sum + leg.totalDistanceMeters),
      lifecycleRevision: trip.revision,
      createdAt: legs.first.startedAt,
      updatedAt: last.lastPointAt ?? last.startedAt,
      routePresentation: trip.presentation,
      captureIntent: last.config.captureIntent,
      qualityPolicyVersion: TrackingPolicyVersions.qualityPolicy,
    );
  }

  /// Forgets a route and everything kept for it.
  void _erase(String trackId) {
    _tracks.remove(trackId);
    _notUploaded.remove(trackId);
    _points.remove(trackId);
    _summaries.remove(trackId);
    _stops.remove(trackId);
    _runs.remove(trackId);
    _exports.removeWhere((_, export) => export.trackId == trackId);
  }

  @override
  TrackingHealthSnapshot get currentHealth {
    final session = currentSession;
    return TrackingHealthSnapshot(
      observedAt: session.observedAt,
      status: session.status,
      readiness: _readiness,
      nativeProtocol: NativeTrackingProtocol.legacy(),
      fixState: session.fixState,
      lastAcceptedAt: session.lastAcceptedAt,
      issues: _healthIssues,
    );
  }

  @override
  Stream<TrackingHealthSnapshot> get healthStream => _health.stream;

  @override
  Future<TrackingDoctorReport> runSetupDoctor() async => TrackingDoctorReport(
        observedAt: _clock().toUtc(),
        findings: <TrackingDoctorFinding>[
          for (final issue in _readiness.issues)
            TrackingDoctorFinding(
              code: issue.code,
              severity: issue.blocking
                  ? TrackingDoctorFindingSeverity.error
                  : TrackingDoctorFindingSeverity.warning,
              applicable: true,
              passed: false,
            ),
        ],
      );

  @override
  Future<TrackingSupportReport> createSupportReport() async =>
      TrackingSupportReport(
        createdAt: _clock().toUtc(),
        protocolVersion: NativeTrackingProtocol.legacy().version,
        capabilities: const <String>[],
        health: currentHealth,
        batteryOptimization: batteryOptimization,
      );

  @override
  Future<BatteryOptimizationState> batteryOptimizationState() async =>
      batteryOptimization;

  @override
  Future<TrackingQualitySummary> trackQualitySummary(String trackId) async =>
      _qualityOf(<Track>[await _requireOwned(trackId, code: _notFound)]);

  static TrackingQualitySummary _qualityOf(Iterable<Track> tracks) {
    final accepted =
        tracks.fold(0, (sum, track) => sum + track.acceptedPointCount);
    final rejected =
        tracks.fold(0, (sum, track) => sum + track.rejectedPointCount);
    return TrackingQualitySummary(
      rawCallbackCount: accepted + rejected,
      acceptedPointCount: accepted,
      rejectedPointCount: rejected,
      qualityRunCount: 0,
      visibleQualityRunCount: 0,
      continuityGapCount: 0,
      lifecycleBoundaryCount: 0,
      staleActivityCount: 0,
    );
  }

  @override
  Future<TrackingQualitySummary> tripQualitySummary(String tripId) async =>
      _noTrip('trip_not_found_in_owner_scope');

  @override
  Future<DerivedGeometryRun> deriveGeometry(
    String trackId, {
    DerivedGeometryRequest request = const DerivedGeometryRequest(),
  }) async {
    final track = await _requireOwned(trackId);
    final now = _clock().toUtc();
    final run = DerivedGeometryRun(
      id: 'fake-run-${_nextOperation++}',
      trackId: trackId,
      name: request.name,
      algorithm: request.algorithm,
      algorithmVersion: request.algorithmVersion,
      configuration: request.processorConfiguration,
      sourceMaximumSequence: track.nextSequence - 1,
      status: DerivedGeometryRunStatus.completed,
      createdAt: now,
      completedAt: now,
      pointCount: track.acceptedPointCount,
    );
    _runs.putIfAbsent(trackId, () => <DerivedGeometryRun>[]).add(run);
    return run;
  }

  @override
  Future<List<DerivedGeometryRun>> listDerivedGeometry(String trackId) async {
    await _requireOwned(trackId);
    return List<DerivedGeometryRun>.unmodifiable(
      _runs[trackId] ?? const <DerivedGeometryRun>[],
    );
  }

  @override
  Future<TrackBundle> loadTrackGeometry(
    String trackId, {
    TrackGeometrySelection geometry = const TrackGeometrySelection.raw(),
  }) async {
    await _requireOwned(trackId);
    return loadTrackBundle(trackId);
  }

  @override
  Future<RouteGeometryReport> assembleTrackRouteGeometry(
    String trackId, {
    RouteGeometryContinuity continuity =
        RouteGeometryContinuity.mergeAutomaticCallbackGaps,
  }) async {
    await _requireOwned(trackId);
    return const RouteGeometryAssembler().assemble(
      sourceParts: <RouteGeometrySourcePart>[
        for (final source in (await loadTrackBundle(trackId)).segments)
          RouteGeometrySourcePart(
            legNumber: 1,
            segment: source.segment,
            points: source.points,
          ),
      ],
      gaps: const <TrackingContinuityGap>[],
      continuity: continuity,
    );
  }

  @override
  Future<void> deleteDerivedGeometry(String trackId, String runId) async {
    await _requireOwned(trackId);
    _runs[trackId]?.removeWhere((run) => run.id == runId);
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _sessions.close();
    await _history.close();
    await _pointStream.close();
    await _health.close();
  }
}

final class _FakeExportOperation implements TrackExportOperation {
  _FakeExportOperation(TrackExportResultV2 result)
      : _result = result,
        _error = null;

  _FakeExportOperation.failed(TrackingException error)
      : _result = null,
        _error = error;

  final TrackExportResultV2? _result;
  final TrackingException? _error;

  @override
  Stream<TrackExportProgress> get progress => switch (_result) {
        final result? => Stream<TrackExportProgress>.value(
            TrackExportProgress(
              pointsWritten: result.pointCount,
              bytesWritten: result.byteLength,
            ),
          ),
        null => const Stream<TrackExportProgress>.empty(),
      };

  @override
  Future<TrackExportResultV2> get result async => _result ?? (throw _error!);

  @override
  Future<void> cancel() async {}
}

final class _FakeShareFile implements PreparedTrackShareFile {
  const _FakeShareFile.of(this.displayName, this.mimeType);

  @override
  final String displayName;

  @override
  final String mimeType;

  @override
  String get path => '/fake/share/$displayName';

  @override
  Future<void> delete() async {}
}

/// [FakeTrackingController] with multi-day Trips, for screens that offer
/// End day, Continue Trip and Complete Trip.
///
/// Every route belongs to a Trip, as in the real controller. Trips refuse
/// what the real one refuses, with the same error codes.
final class FakeTrackingTripController extends FakeTrackingController
    implements TrackingTripController {
  FakeTrackingTripController({
    super.owner,
    super.clock,
    super.readiness,
  });

  final Map<String, _FakeTrip> _trips = <String, _FakeTrip>{};

  @override
  Iterable<_FakeTrip> get _storedTrips => _trips.values;

  @override
  Future<TrackStartResult> startNewTrack(TrackStartRequest request) async {
    final result = await super.startNewTrack(request);
    _trips[result.trackId] = _FakeTrip(result.trackId);
    return result;
  }

  @override
  Track seedInterruptedTrack({
    String trackId = 'fake-interrupted-track',
    String? routeId,
    TrackingConfig config = const TrackingConfig(),
  }) {
    final track = super.seedInterruptedTrack(
      trackId: trackId,
      routeId: routeId,
      config: config,
    );
    _trips[trackId] = _FakeTrip(trackId)..hasDays = true;
    _publish();
    return track;
  }

  @override
  Future<TripStartResult> startTrip(TripStartRequest request) async {
    final started = await startNewTrack(TrackStartRequest(
      owner: _owner,
      routeId: request.routeId,
      requestedTrackId: request.requestedTripId,
      config: request.config,
    ));
    final trip = _trips[started.trackId]!
      ..hasDays = true
      ..presentation = request.routePresentation
      ..dayLabels[started.trackId] = request.dayLabel;
    _publish();
    calls.add(FakeTrackingCall('startTrip', <String, Object?>{
      'tripId': trip.id,
    }));
    return TripStartResult(trip: _tripOf(trip), leg: _legsOf(trip).last);
  }

  @override
  Future<TripLifecycleResult> endCurrentDay({
    String reason = 'day_completed',
    String? operationId,
  }) async {
    final track = _currentTrack;
    final trip = track == null ? null : _tripWith(track.id);
    if (trip == null) {
      throw const TrackingTripException(
        code: 'trip_not_active',
        message: 'There is no active Trip to end for the day.',
      );
    }
    calls.add(FakeTrackingCall('endCurrentDay', <String, Object?>{
      'tripId': trip.id,
    }));
    trip.dayEnded = true;
    await completeCurrentTrack(reason: reason);
    return _lifecycle(trip);
  }

  @override
  Future<TripContinueResult> continueTrip(
    String tripId, {
    TrackingConfig? config,
    String? operationId,
    bool confirmCompletedTripContinuation = false,
  }) async {
    final trip = _requireTrip(tripId);
    _requireReady();
    final status = _statusOf(trip);
    if (status == TripStatus.failed) {
      throw TrackingTripException(
        code: 'trip_not_continuable',
        message: 'A failed Trip cannot be continued.',
        tripId: tripId,
      );
    }
    if (status == TripStatus.completed && !confirmCompletedTripContinuation) {
      throw TrackingTripException(
        code: 'completed_trip_confirmation_required',
        message:
            'Explicit confirmation is required to continue a completed Trip.',
        tripId: tripId,
      );
    }
    _requireNoOtherRecording(trip);
    calls.add(FakeTrackingCall('continueTrip', <String, Object?>{
      'tripId': tripId,
    }));
    final last = _tracks[trip.legs.last]!;
    final TripContinueDisposition disposition;
    if (last.status == TrackStatus.active) {
      disposition = TripContinueDisposition.reusedActiveLeg;
    } else if (last.isResumable) {
      _resume(last);
      disposition = TripContinueDisposition.resumedInterruptedLeg;
    } else {
      final started = _start(
        TrackStartRequest(owner: _owner, config: config ?? last.config),
        routeId: last.routeId,
      );
      trip
        ..legs.add(started.trackId)
        ..hasDays = true
        ..dayEnded = false
        ..completed = false
        ..revision += 1;
      _publish();
      disposition = TripContinueDisposition.createdLeg;
    }
    return TripContinueResult(
      trip: _tripOf(trip),
      leg: _legsOf(trip).last,
      disposition: disposition,
    );
  }

  @override
  Future<TripLifecycleResult> completeTrip(
    String tripId, {
    String reason = 'trip_completed',
    String? operationId,
  }) async {
    final trip = _requireTrip(tripId);
    if (_statusOf(trip) == TripStatus.failed) {
      throw TrackingTripException(
        code: 'trip_not_completable',
        message: 'A failed Trip leg cannot be completed.',
        tripId: tripId,
      );
    }
    final last = _tracks[trip.legs.last]!;
    if (!last.isTerminal) _requireNoOtherRecording(trip);
    calls.add(FakeTrackingCall('completeTrip', <String, Object?>{
      'tripId': tripId,
    }));
    trip
      ..dayEnded = false
      ..completed = true
      ..revision += 1;
    if (!last.isTerminal) _complete(last, reason);
    _publish();
    return _lifecycle(trip);
  }

  @override
  CurrentTrip? _tripShownWith(Track? track) {
    final Trip? trip;
    if (track == null) {
      trip = (_trips.values
              .where(_owns)
              .map(_tripOf)
              .where((trip) => trip.status == TripStatus.suspended)
              .toList()
            ..sort((a, b) => a.startedAt.compareTo(b.startedAt)))
          .lastOrNull;
    } else {
      final day = _tripWith(track.id);
      trip = day == null || !day.hasDays ? null : _tripOf(day);
    }
    return trip == null
        ? null
        : CurrentTrip(
            id: trip.id,
            routeId: trip.routeId,
            startedAt: trip.startedAt,
            dayNumber: trip.legCount,
            isBetweenDays: track == null,
          );
  }

  void _requireNoOtherRecording(_FakeTrip trip) {
    final current = _currentTrack;
    if (current?.status != TrackStatus.active ||
        trip.legs.contains(current!.id)) {
      return;
    }
    throw TrackingTripException(
      code: 'active_trip_conflict',
      message: 'Another Trip records.',
      tripId: trip.id,
    );
  }

  @override
  Future<Trip?> getTrip(String tripId) async {
    final trip = _trips[tripId];
    return trip == null || !_owns(trip) ? null : _tripOf(trip);
  }

  @override
  Future<TripPage> listTripPage(TripQuery query) async {
    _requireOwner(query.owner);
    final trips = _trips.values.where(_owns).map(_tripOf).where((trip) =>
        query.statuses.isEmpty || query.statuses.contains(trip.status));
    final (items, next) = _page(
      trips,
      (trip) => (trip.startedAt, trip.id),
      limit: query.limit,
      cursor: query.cursor,
    );
    return TripPage(items: items, nextCursor: next);
  }

  @override
  Future<TripBundle> loadTripBundle(String tripId) async {
    final trip = _requireTrip(tripId);
    return TripBundle(
      trip: _tripOf(trip),
      legs: _legsOf(trip),
      gaps: const <TrackingContinuityGap>[],
    );
  }

  @override
  Future<RouteGeometryReport> assembleTripRouteGeometry(
    String tripId, {
    RouteGeometryContinuity? continuity,
  }) async {
    final trip = _requireTrip(tripId);
    final parts = <RouteGeometrySourcePart>[
      for (final leg in _legsOf(trip))
        for (final source in (await loadTrackBundle(leg.trackId)).segments)
          RouteGeometrySourcePart(
            legNumber: leg.legNumber,
            segment: source.segment,
            points: source.points,
          ),
    ];
    return const RouteGeometryAssembler().assemble(
      sourceParts: parts,
      gaps: const <TrackingContinuityGap>[],
      continuity: continuity ?? trip.presentation.geometryContinuity,
    );
  }

  @override
  Future<TripExportResult> exportTrip({
    required String tripId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    MultiDayRoutePresentation? routePresentationOverride,
  }) async {
    if (options.geometry is! RawTrackGeometry) {
      throw const TrackingStorageException(
        code: 'trip_derived_geometry_unsupported',
        message: 'Combined Trip export currently requires raw geometry.',
      );
    }
    final fake = _requireTrip(tripId);
    final trip = _tripOf(fake);
    if (trip.status != TripStatus.completed &&
        !options.allowIncompleteTrackSnapshot) {
      throw const TrackingStorageException(
        code: 'export_trip_incomplete',
        message: 'Only completed Trips can be exported by default.',
      );
    }
    final continuity =
        (routePresentationOverride ?? fake.presentation).geometryContinuity;
    final report =
        await assembleTripRouteGeometry(tripId, continuity: continuity);
    final extension = switch (format) {
      TrackExportFormat.geoJson => 'geojson',
      TrackExportFormat.kml => 'kml',
      TrackExportFormat.gpx => 'gpx',
    };
    final name = fileName ?? '${trip.routeId ?? trip.id}.$extension';
    calls.add(FakeTrackingCall('exportTrip', <String, Object?>{
      'tripId': tripId,
    }));
    return TripExportResult(
      tripId: tripId,
      lifecycleRevision: trip.lifecycleRevision,
      format: format,
      fileName: name,
      mimeType: 'application/octet-stream',
      path: '/fake/$name',
      pointCount: trip.acceptedPointCount,
      sourceSegmentCount: report.sourceSegmentCount,
      geometryPartCount: report.geometryPartCount,
      gapCount: 0,
      inferredConnectorCount: report.inferredConnectorCount,
      geometryContinuity: continuity,
    );
  }

  @override
  Future<PreparedTrackShareFile> prepareTripForSharing({
    required String tripId,
    required TrackExportFormat format,
    TrackExportOptions options = const TrackExportOptions(),
    String? fileName,
    MultiDayRoutePresentation? routePresentationOverride,
  }) async {
    final result = await exportTrip(
      tripId: tripId,
      format: format,
      options: options,
      fileName: fileName,
      routePresentationOverride: routePresentationOverride,
    );
    return _FakeShareFile.of(result.fileName, result.mimeType);
  }

  @override
  Future<void> deleteTrip(String tripId) async {
    final trip = _requireTrip(tripId);
    final status = _statusOf(trip);
    if (status == TripStatus.active || status == TripStatus.suspended) {
      throw TrackingTripException(
        code: 'trip_not_terminal',
        message: 'Only a terminal Trip can be deleted.',
        tripId: tripId,
      );
    }
    calls.add(FakeTrackingCall('deleteTrip', <String, Object?>{
      'tripId': tripId,
    }));
    _trips.remove(tripId);
    trip.legs.forEach(_erase);
    _history.add(const TrackHistoryEvent(kind: TrackHistoryChangeKind.deleted));
    _publish();
  }

  Iterable<Track> _tracksOf(String tripId) =>
      _requireTrip(tripId).legs.map((id) => _tracks[id]!);

  @override
  Future<TripSummary> tripSummary(String tripId) async {
    final trip = _tripOf(_requireTrip(tripId));
    final legs = _tracksOf(tripId).map(_summaryOf).toList();
    int count(int Function(RouteSummary leg) of) =>
        legs.fold(0, (sum, leg) => sum + of(leg));
    Duration time(Duration Function(RouteSummary leg) of) =>
        legs.fold(Duration.zero, (sum, leg) => sum + of(leg));
    final steps = legs.map((leg) => leg.stepCount).nonNulls;
    return TripSummary(
      tripId: tripId,
      startedAt: trip.startedAt,
      endedAt: trip.endedAt,
      firstFixAt: legs.map((leg) => leg.firstFixAt).nonNulls.firstOrNull,
      lastFixAt: legs.map((leg) => leg.lastFixAt).nonNulls.lastOrNull,
      legCount: legs.length,
      distanceMeters: legs.fold(0, (sum, leg) => sum + leg.distanceMeters),
      acceptedPointCount: count((leg) => leg.acceptedPointCount),
      rejectedPointCount: count((leg) => leg.rejectedPointCount),
      segmentCount: count((leg) => leg.segmentCount),
      recording: time((leg) => leg.recording),
      moving: time((leg) => leg.moving),
      stopped: time((leg) => leg.stopped),
      stopCount: count((leg) => leg.stopCount),
      stepCount: steps.isEmpty ? null : steps.fold<int>(0, (a, b) => a + b),
      qualityEventCount: count((leg) => leg.qualityEventCount),
      visibleGapCount: count((leg) => leg.visibleGapCount),
      stopEvidenceRunCount: count((leg) => leg.stopEvidenceRunCount),
      updatedAt: legs.last.updatedAt,
    );
  }

  @override
  Future<RouteMap> loadTripMap(
    String tripId, {
    RouteGeometryView? view,
    RouteGeometryContinuity? continuity,
    bool Function()? isCancelled,
  }) async {
    FakeTrackingController._checkCancelled(isCancelled);
    final views = FakeTrackingController._viewsOf(_tracksOf(tripId));
    return RouteMap(
      geometry: await assembleTripRouteGeometry(tripId, continuity: continuity),
      view: views.contains(view) ? view! : views.first,
      views: views,
      stops: await listTripStops(tripId),
      tripSummary: await tripSummary(tripId),
    );
  }

  @override
  Future<List<TrackStop>> listTripStops(String tripId) async =>
      List<TrackStop>.unmodifiable(<TrackStop>[
        for (final track in _tracksOf(tripId)) ...?_stops[track.id],
      ]);

  @override
  Future<TrackingQualitySummary> tripQualitySummary(String tripId) async =>
      await getTrip(tripId) == null
          ? FakeTrackingController._noTrip('trip_not_found_in_owner_scope')
          : FakeTrackingController._qualityOf(_tracksOf(tripId));

  @override
  Future<void> deleteTrack(String trackId) async {
    _requireOnlyLeg(trackId);
    await super.deleteTrack(trackId);
  }

  @override
  Future<TrackErasureReport> eraseTrackEverywhere(
    EraseTrackRequest request,
  ) async {
    if (request.confirmed) _requireOnlyLeg(request.trackId);
    return super.eraseTrackEverywhere(request);
  }

  @override
  void _erase(String trackId) {
    _trips.remove(_tripWith(trackId)?.id);
    super._erase(trackId);
  }

  /// One day of several can't go alone.
  void _requireOnlyLeg(String trackId) {
    if ((_tripWith(trackId)?.legs.length ?? 0) > 1) {
      throw TrackingStorageException(
        code: 'track_is_trip_leg',
        message: 'Delete the containing Trip instead of one internal leg.',
        trackId: trackId,
      );
    }
  }

  _FakeTrip? _tripWith(String trackId) =>
      _trips.values.where((trip) => trip.legs.contains(trackId)).firstOrNull;

  bool _owns(_FakeTrip trip) => _owner.owns(_tracks[trip.id]!);

  _FakeTrip _requireTrip(String tripId) {
    final trip = _trips[tripId];
    if (trip == null || !_owns(trip)) {
      throw const TrackingOwnershipException(
        code: 'owner_scope_conflict',
        message: 'The Trip is not available in this owner scope.',
      );
    }
    return trip;
  }

  List<TripLeg> _legsOf(_FakeTrip trip) => <TripLeg>[
        for (final (index, id) in trip.legs.indexed)
          TripLeg(
            tripId: trip.id,
            trackId: id,
            legNumber: index + 1,
            startedAt: _tracks[id]!.startedAt,
            endedAt: _tracks[id]!.endedAt,
            dayLabel: trip.dayLabels[id],
            routePresentation: trip.presentation,
            trackStatus: _tracks[id]!.status,
          ),
      ];

  TripLifecycleResult _lifecycle(_FakeTrip trip) => TripLifecycleResult(
        trip: _tripOf(trip),
        leg: _legsOf(trip).last,
        status: currentStatus,
      );
}

/// One Trip of a [FakeTrackingTripController]; its first route names it.
final class _FakeTrip {
  _FakeTrip(this.id) : legs = <String>[id];

  final String id;
  final List<String> legs;
  final Map<String, String?> dayLabels = <String, String?>{};
  MultiDayRoutePresentation presentation =
      MultiDayRoutePresentation.separateRecordedParts;
  bool dayEnded = false;

  /// Whether it was completed, also after its last day was aborted.
  bool completed = false;

  /// Whether it is a Trip, and not the one every single route has.
  bool hasDays = false;
  int revision = 1;
}
