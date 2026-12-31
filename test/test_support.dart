import 'dart:io';

import 'package:flutter_background_location_tracker/src/domain/activity_snapshot.dart';
import 'package:flutter_background_location_tracker/src/domain/location_sample.dart';
import 'package:flutter_background_location_tracker/src/domain/route_summary.dart';
import 'package:flutter_background_location_tracker/src/domain/track_geodesy.dart';
import 'package:flutter_background_location_tracker/src/domain/track_point.dart';
import 'package:flutter_background_location_tracker/src/domain/tracker_status.dart';
import 'package:flutter_background_location_tracker/src/domain/tracking_config.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_background_location_tracker/src/storage/track_repository.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

final class RepositoryHarness {
  /// Opens an in-memory database, or the file at [path] so that a test can
  /// also open it directly, for example to pin an older policy version.
  RepositoryHarness({
    TrackingConfig? config,
    this.path,
    this.databaseFactory,
  }) : config = config ?? const TrackingConfig();

  final TrackingConfig config;
  final String? path;

  /// Replaces the FFI factory, for example with a logging wrapper.
  final DatabaseFactory? databaseFactory;
  DateTime now = DateTime.utc(2026, 7, 20, 8);

  late final SqliteTrackRepository repository;
  var _nextId = 0;

  Future<void> initialize() async {
    sqfliteFfiInit();
    final file = path;
    repository = SqliteTrackRepository(
      path: file ?? inMemoryDatabasePath,
      databaseFactoryOverride: databaseFactory ?? databaseFactoryFfi,
      clock: () => now,
      idGenerator: () => 'generated-${_nextId++}',
      singleInstance: file == null,
    );
    await repository.initialize();
  }

  Future<String> createActiveTrack({String trackId = 'track-1'}) async {
    final created = await repository.createTrack(
      userId: 'user-1',
      organizationId: 'org-1',
      config: config,
      requestedTrackId: trackId,
    );
    await repository.markTrackActive(created);
    return created;
  }

  Future<TrackPoint> append({
    required String trackId,
    required double latitude,
    required double longitude,
    DateTime? capturedAt,
    bool accepted = true,
    int qualityFlags = TrackPointQualityFlag.none,
    String? rejectionReason,
    bool isMocked = false,
    bool mockDetectionAvailable = false,
    TrackingActivityType activityType = TrackingActivityType.unknown,
    int activityConfidence = 0,
    MotionState motionState = MotionState.unknown,
    String? eventId,
    String? sourceTrackId,
    DateTime? nativeReceivedAt,
    int? providerTimeDeltaMsAtReceipt,
    int? monotonicFixNanos,
    int? monotonicReceivedNanos,
    String? monotonicDomainId,
  }) {
    final timestamp = capturedAt ?? now;
    return repository.appendPoint(
      PointWriteRequest(
        trackId: trackId,
        sample: LocationSample(
          latitude: latitude,
          longitude: longitude,
          capturedAt: timestamp,
          horizontalAccuracy: 5,
          isMocked: isMocked,
          mockDetectionAvailable: mockDetectionAvailable,
          mockEvidence: isMocked ? 'test_provider' : null,
          provider: 'test',
          eventId: eventId,
          trackId: sourceTrackId,
          nativeReceivedAt: nativeReceivedAt,
          providerTimeDeltaMsAtReceipt: providerTimeDeltaMsAtReceipt,
          monotonicFixNanos: monotonicFixNanos,
          monotonicReceivedNanos: monotonicReceivedNanos,
          monotonicDomainId: monotonicDomainId,
        ),
        activity: ActivitySnapshot(
          type: activityType,
          confidence: activityConfidence,
          recordedAt: timestamp,
        ),
        motionState: motionState,
        accepted: accepted,
        qualityFlags: qualityFlags,
        rejectionReason: rejectionReason,
      ),
    );
  }
}

/// What the stored totals of [trackIds] differ in from a full recalculation
/// (`RouteSummaryStore.refresh`), as "route field: stored, recalculated".
///
/// Every write keeps the totals of its route up to date by itself; this says
/// where one did not. Totals that say they are still to be recalculated are
/// left out. The recalculated totals stay behind, so ask when the checks of
/// the stored ones are done.
///
/// The recalculation takes the numbers of fixes and parts and the measured
/// distance from the route's own row, so here they are counted again from
/// the fixes themselves. The cleaned and the corrected distance come from a
/// derivation of their own and are compared only with what was stored. A
/// route whose totals are not stored at all gets them when they are read
/// here, so this cannot name it.
Future<List<String>> totalsThatDiffer(
  SqliteTrackRepository repository,
  Iterable<String> trackIds,
) async {
  final differences = <String>[];
  for (final trackId in trackIds) {
    final stored = await repository.routeSummary(trackId);
    if (stored == null || stored.isPending) continue;
    final route = await repository.loadTrackBundle(trackId);
    var accepted = 0;
    var rejected = 0;
    var length = 0.0;
    for (final part in route.segments) {
      TrackPoint? last;
      for (final point in part.points) {
        if (!point.accepted) {
          rejected += 1;
          continue;
        }
        accepted += 1;
        if (last != null) {
          length += TrackGeodesy.sphericalHaversineMeters(
            last.latitude,
            last.longitude,
            point.latitude,
            point.longitude,
          );
        }
        last = point;
      }
    }
    final counted = <String, (Object, Object)>{
      'acceptedPoints': (stored.acceptedPointCount, accepted),
      'rejectedPoints': (stored.rejectedPointCount, rejected),
      'segments': (stored.segmentCount, route.segments.length),
    };
    for (final MapEntry(key: field, value: (kept, found)) in counted.entries) {
      if (kept != found) {
        differences.add('$trackId $field: stored $kept, counted $found');
      }
    }
    if ((stored.distanceMeters - length).abs() >
        1e-6 * (length < 1 ? 1 : length)) {
      differences.add('$trackId distance: stored ${stored.distanceMeters}, '
          'measured $length');
    }
    await repository.refreshRouteSummary(trackId);
    final recalculated = (await repository.routeSummary(trackId))!;
    final before = _totals(stored);
    final after = _totals(recalculated);
    for (final field in before.keys) {
      if (before[field] != after[field]) {
        differences.add('$trackId $field: stored ${before[field]}, '
            'recalculated ${after[field]}');
      }
    }
  }
  return differences;
}

/// Every field of [summary] but the time it was written.
Map<String, Object?> _totals(RouteSummary summary) => <String, Object?>{
      'startedAt': summary.startedAt,
      'endedAt': summary.endedAt,
      'firstFixAt': summary.firstFixAt,
      'lastFixAt': summary.lastFixAt,
      'distance': summary.distanceMeters,
      'cleanedDistance': summary.cleanedDistanceMeters,
      'cleanedRunId': summary.cleanedRunId,
      'correctedDistance': summary.correctedDistanceMeters,
      'stepCountStoppedAt': summary.stepCountStoppedAt,
      'acceptedPoints': summary.acceptedPointCount,
      'rejectedPoints': summary.rejectedPointCount,
      'segments': summary.segmentCount,
      'recording': summary.recording,
      'moving': summary.moving,
      'stopped': summary.stopped,
      'stops': summary.stopCount,
      'maxSpeed': summary.maxSpeedMetersPerSecond,
      'steps': summary.stepCount,
      'qualityEvents': summary.qualityEventCount,
      'stopEvidenceRuns': summary.stopEvidenceRunCount,
      'visibleGaps': summary.visibleGapCount,
      'stopsSource': summary.stopsSource,
      'isPending': summary.isPending,
    };

String readFixture(String relativePath) =>
    File('test/fixtures/$relativePath').readAsStringSync().replaceAll(
          '\r\n',
          '\n',
        );

/// Runs [write] on a second connection to a database a client has open, again
/// while the client's commits keep it locked. SQLite's own waiting would
/// block the isolate both connections share.
Future<T> retryWhileLocked<T>(Future<T> Function() write) async {
  for (var attempt = 0;; attempt += 1) {
    try {
      return await write();
    } on DatabaseException catch (error) {
      if (attempt >= 100 || error.getResultCode() != 5) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
}
