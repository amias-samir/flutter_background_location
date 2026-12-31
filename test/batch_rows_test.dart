import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker_testing.dart';
import 'package:flutter_background_location_tracker/src/application/point_ingest.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'stop_replay_support.dart';
import 'test_support.dart';

// What the next fix of a batch needs stays in memory, and what the fixes write
// is sent together. Random routes, with everything that can happen on the way,
// have to leave the same rows in every table as fixes stored one by one, each
// from what the database says.

final _t0 = DateTime.utc(2026, 11, 18, 6);

/// Walks, rides and stops, outdoors and in, with silences, restarts of the
/// phone's recording, poor fixes, jumps, fixes handed over twice and a step
/// counter that comes and goes.
List<LocationSample> _randomRoute(int seed, String trackId) {
  const metersPerDegree = syntheticMetersPerDegree;
  final random = math.Random(seed);
  double gauss() {
    final u = 1 - random.nextDouble();
    return math.sqrt(-2 * math.log(u)) *
        math.cos(2 * math.pi * random.nextDouble());
  }

  final fixes = <LocationSample>[];
  var at = _t0.add(const Duration(seconds: 1));
  var x = 0.0, y = 0.0, heading = 0.0;
  var generation = 0, steps = 0, reboot = 0;
  var pending = <ActivitySnapshot>[];
  String? blocked;
  for (var leg = 0; leg < 9; leg += 1) {
    final kind = random.nextInt(4); // walk, ride, stop, indoor stop
    final count = kind >= 2 ? 10 + random.nextInt(35) : 12 + random.nextInt(30);
    final speed = kind == 0
        ? 1.3
        : kind == 1
            ? 9.0 + random.nextDouble() * 6
            : 0.0;
    heading += random.nextDouble() * 3;
    if (random.nextInt(3) == 0) {
      at = at.add(Duration(seconds: 30 + random.nextInt(900)));
      if (random.nextBool()) {
        generation += 1;
        steps = 0;
        if (random.nextInt(4) == 0) reboot += 1;
        if (random.nextBool()) blocked = 'location_services_disabled';
      }
    }
    for (var i = 0; i < count; i += 1) {
      final interval = kind >= 2 ? 20 : 5;
      at = at.add(Duration(seconds: interval));
      x += speed * interval * math.cos(heading);
      y += speed * interval * math.sin(heading);
      if (speed > 0) steps += kind == 0 ? 8 : 0;
      final type = kind == 0
          ? TrackingActivityType.walking
          : kind == 1
              ? TrackingActivityType.inVehicle
              : TrackingActivityType.stationary;
      if (random.nextInt(3) != 0) {
        pending.add(ActivitySnapshot(
          type: random.nextInt(12) == 0 ? TrackingActivityType.unknown : type,
          confidence: 50 + random.nextInt(50),
          recordedAt: at.subtract(Duration(seconds: random.nextInt(5))),
          source: 'android_activity_recognition',
          rawType: type.name,
        ));
      }
      final poor = random.nextInt(kind == 3 ? 2 : 15) == 0;
      final sigma =
          poor ? 30 + random.nextDouble() * 90 : 3 + random.nextDouble() * 5;
      final jump = random.nextInt(140) == 0 ? 3000.0 : 0.0;
      final moved = speed > 0;
      final evidence = random.nextInt(5) == 0
          ? MotionEvidenceSnapshot(
              nativeForegroundState: random.nextBool() ? 'background' : null,
              state:
                  moved ? FusedMotionState.moving : FusedMotionState.stationary,
              confidence: 70,
              policyVersion: 1,
              observedAt: at.subtract(const Duration(seconds: 2)),
              generation: generation,
              reason: 'test',
              supportingSources: const <MotionEvidenceSource>{},
              conflictingSources: const <MotionEvidenceSource>{},
            )
          : null;
      final coverage = random.nextInt(4) == 0
          ? StepCoverage(
              state: StepCoverageState
                  .values[random.nextInt(StepCoverageState.values.length)],
              countedThrough: at,
              lastRiseAt: at.subtract(const Duration(seconds: 7)),
            )
          : null;
      final fix = LocationSample(
        latitude: syntheticOrigin.latitude +
            (y + gauss() * sigma * 0.5 + jump) / metersPerDegree,
        longitude: syntheticOrigin.longitude +
            (x + gauss() * sigma * 0.5) /
                (metersPerDegree *
                    math.cos(syntheticOrigin.latitude * math.pi / 180)),
        capturedAt: at,
        altitude: 1300 + gauss(),
        horizontalAccuracy: sigma,
        verticalAccuracy: 3,
        speed:
            random.nextInt(10) == 0 ? null : math.max(0, speed + gauss() * 0.3),
        speedAccuracy: 0.3 + random.nextDouble() * (poor ? 4 : 1),
        heading: moved ? (heading * 180 / math.pi) % 360 : null,
        headingAccuracy: moved ? 8 : null,
        provider: random.nextInt(20) == 0 ? 'network' : 'fused',
        eventId: 'fix-${fixes.length}',
        trackId: trackId,
        capturedActivity: pending.isEmpty ? null : pending.last,
        capturedMotionState:
            moved ? MotionState.moving : MotionState.stationary,
        samplingProfile:
            moved ? SamplingProfile.moving : SamplingProfile.stationary,
        capturedMotionEvidence: evidence,
        nativeReceivedAt: at.add(const Duration(milliseconds: 100)),
        providerTimeDeltaMsAtReceipt: 100,
        monotonicFixNanos: at.difference(_t0).inMicroseconds * 1000,
        monotonicDomainId: 'boot-$reboot',
        captureGenerationId: 'generation-$generation',
        nativeLifecycle: TrackerLifecycle.tracking,
        captureBlockedBy: blocked,
        mockDetectionAvailable: true,
        activityReadings: pending,
        stepCount: random.nextInt(6) == 0 ? null : steps,
        stepCoverage: coverage,
      );
      blocked = null;
      pending = <ActivitySnapshot>[];
      fixes.add(fix);
      if (random.nextInt(25) == 0) {
        fixes.add(fixes[random.nextInt(fixes.length)]);
      }
    }
  }
  return fixes;
}

/// Records the route and returns every row, table by table.
Future<List<String>> _record(
  int seed,
  RouteRecordingDetail detail, {
  int? batchLimit,
}) async {
  pointBatchLimit = batchLimit;
  final folder = await Directory.systemTemp.createTemp('fbl-rows-');
  addTearDown(() => folder.delete(recursive: true));
  final path = '${folder.path}/route.sqlite';
  final harness = RepositoryHarness(path: path)..now = _t0;
  await harness.initialize();
  final adapter = FakeTrackerAdapter();
  final client = await TrackingClient.openWithTrips(
    owner: syntheticOwner,
    repository: harness.repository,
    trackerAdapter: adapter,
    exportFileWriter: FakeExportFileWriter(),
    configuration: TrackingConfiguration(recordingDetail: detail),
    clock: () => harness.now,
  );
  final trackId = (await client.startTrip(
    const TripStartRequest(requestedTripId: 'rows', config: TrackingConfig()),
  ))
      .leg
      .trackId;
  final fixes = _randomRoute(seed, trackId);
  var seen = 0;
  final points = client.pointStream.listen((_) => seen += 1);
  Future<void> until(int count) async {
    for (var attempt = 0; seen < count; attempt += 1) {
      if (attempt == 5000) fail('$seen of $count fixes were stored.');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  // The first fix alone: a batch needs to know the route's configuration.
  adapter.emitLocation(fixes.first);
  await until(1);
  fixes.skip(1).forEach(adapter.emitLocation);
  await until(fixes.length);
  await points.cancel();
  await client.pauseCurrentTrack();
  await client.dispose();
  await harness.repository.close();

  final raw = await databaseFactoryFfi.openDatabase(
    path,
    options: OpenDatabaseOptions(singleInstance: false, readOnly: true),
  );
  // An ID counts for the row it names, not for the order IDs were made in.
  final ids = <String, String>{};
  final id = RegExp(
    r'generated-\d+|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}',
  );
  final rows = <String>[];
  for (final table in await raw.rawQuery(
    "SELECT name FROM sqlite_master WHERE type = 'table' "
    "AND name NOT LIKE 'sqlite%' ORDER BY name",
  )) {
    final name = table['name']! as String;
    // A batch writes the diagnostic events of its gaps after its commit.
    final ordered = name != 'tracking_health_events';
    final content = <String>[
      for (final row in await raw.query(name))
        '$name $row'.replaceAllMapped(
          id,
          (match) => ordered
              ? ids.putIfAbsent(match[0]!, () => 'id-${ids.length}')
              : 'id',
        ),
    ];
    rows.addAll(ordered ? content : (content..sort()));
  }
  await raw.close();
  return rows;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => pointBatchLimit = null);

  for (final detail in <RouteRecordingDetail>[
    RouteRecordingDetail.clean,
    RouteRecordingDetail.full,
  ]) {
    test('waiting fixes leave the rows of one by one (${detail.name})',
        () async {
      for (var seed = 0; seed < 5; seed += 1) {
        final oneByOne = await _record(seed, detail, batchLimit: 1);
        final together = await _record(seed, detail);
        expect(together, oneByOne, reason: 'route $seed');
      }
    });
  }
}
