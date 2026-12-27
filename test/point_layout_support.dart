import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_background_location_tracker/src/domain/activity_snapshot.dart';
import 'package:flutter_background_location_tracker/src/domain/location_sample.dart';
import 'package:flutter_background_location_tracker/src/domain/track_point.dart';
import 'package:flutter_background_location_tracker/src/domain/tracker_status.dart';
import 'package:flutter_background_location_tracker/src/storage/derived_path_codec.dart';
import 'package:flutter_background_location_tracker/src/storage/point_layout_store.dart';
import 'package:flutter_background_location_tracker/src/storage/sqlite_track_repository.dart';
import 'package:flutter_background_location_tracker/src/storage/track_repository.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

// Helpers for route database schema 21: points as a phone delivers them, and
// the way back to the layout of schema 20.

final DateTime layoutStart = DateTime.utc(2026, 12, 27, 6);

String _uuid(math.Random random) {
  String hex(int digits) => <String>[
        for (var i = 0; i < digits; i += 1)
          random.nextInt(16).toRadixString(16),
      ].join();
  return '${hex(8)}-${hex(4)}-4${hex(3)}-a${hex(3)}-${hex(12)}';
}

/// [count] fixes with everything a phone sends: a new capture generation
/// every [generationFixes], two sampling profiles, some fixes from the
/// network, activity readings on every third.
List<LocationSample> phoneFixes(
  String trackId,
  int count, {
  int seed = 1,
  int first = 0,
  int generationFixes = 700,
}) {
  final random = math.Random(seed);
  final domain = _uuid(random);
  var generation = '';
  var session = layoutStart;
  return <LocationSample>[
    for (var index = first; index < first + count; index += 1)
      () {
        if (index == first || index % generationFixes == 0) {
          generation = _uuid(random);
          session = layoutStart.add(Duration(seconds: 5 * index));
        }
        final at = layoutStart.add(
          Duration(seconds: 5 * index, microseconds: random.nextInt(900000)),
        );
        final still = index % 100 > 80;
        final network = index % 97 == 0;
        final activity = ActivitySnapshot(
          type: still
              ? TrackingActivityType.stationary
              : TrackingActivityType.walking,
          confidence: 60 + random.nextInt(40),
          recordedAt: at.subtract(const Duration(seconds: 4)),
          source: still ? 'activity_recognition' : 'activity_transition',
          rawType: still ? 'still' : 'walking',
          probabilities: <TrackingActivityType, int>{
            TrackingActivityType.walking: random.nextInt(100),
          },
        );
        return LocationSample(
          latitude: 0.5 + index * 4e-5 + random.nextDouble() * 1e-5,
          longitude: 0.5 + random.nextDouble() * 1e-5,
          capturedAt: at,
          altitude: 1300 + random.nextDouble(),
          horizontalAccuracy: 3 + random.nextDouble() * 4,
          verticalAccuracy: 2 + random.nextDouble(),
          speed: 1.2 + random.nextDouble(),
          speedAccuracy: random.nextDouble(),
          heading: random.nextDouble() * 360,
          headingAccuracy: random.nextDouble() * 20,
          provider: network ? 'network' : 'fused',
          eventId: _uuid(random),
          trackId: trackId,
          capturedActivity: activity,
          nativeReceivedAt: at.add(const Duration(milliseconds: 350)),
          providerTimeDeltaMsAtReceipt: 350,
          monotonicFixNanos: 5000000000 * index + 1234567,
          monotonicReceivedNanos: 5000000000 * index + 351234567,
          monotonicDomainId: domain,
          captureGenerationId: generation,
          nativeSessionStartedAt: session,
          nativeLifecycle: TrackerLifecycle.tracking,
          samplingProfile:
              still ? SamplingProfile.stationary : SamplingProfile.moving,
          mockDetectionAvailable: true,
          isProducedByAccessory: index % 500 > 450 ? true : null,
          activityReadings: index % 3 == 0
              ? <ActivitySnapshot>[activity]
              : const <ActivitySnapshot>[],
        );
      }(),
  ];
}

/// Stores [fixes] with [repository] as a journal page is stored.
Future<void> storeFixes(
  SqliteTrackRepository repository,
  String trackId,
  List<LocationSample> fixes,
) async {
  for (var start = 0; start < fixes.length; start += 100) {
    await repository.ingestBatch((session) async {
      for (final (offset, fix) in fixes
          .sublist(start, math.min(start + 100, fixes.length))
          .indexed) {
        final accepted = (start + offset) % 7 != 6;
        await session.append(
          PointWriteRequest(
            trackId: trackId,
            sample: fix,
            activity: fix.capturedActivity!,
            motionState: MotionState.moving,
            accepted: accepted,
            qualityFlags: accepted ? 0 : TrackPointQualityFlag.duringStop,
            rejectionReason: accepted ? null : 'stationary_hold',
          ),
          null,
          null,
        );
      }
    });
  }
}

/// Every value of [point], for comparing two ways it is stored.
String valuesOf(TrackPoint point, {bool readings = true}) => <Object?>[
      point.id,
      point.trackId,
      point.segmentId,
      point.sequence,
      point.latitude,
      point.longitude,
      point.altitude,
      point.horizontalAccuracy,
      point.verticalAccuracy,
      point.speed,
      point.speedAccuracy,
      point.heading,
      point.headingAccuracy,
      point.capturedAt,
      point.persistedAt,
      point.activityType,
      point.activityConfidence,
      point.activitySource,
      point.activityRawType,
      point.activityEvidenceState,
      point.activityAge,
      point.activityProbabilities,
      point.activityRecordedAt,
      if (readings)
        for (final reading in point.activityReadings) reading.toStoredMap(),
      point.nativeForegroundState,
      point.screenInteractive,
      point.batterySaverActive,
      point.motionEvidenceId,
      point.motionState,
      point.provider,
      point.mockAssessment,
      point.mockEvidence,
      point.nativeEventId,
      point.configurationEpochId,
      point.nativeReceivedAt,
      point.providerTimeDeltaMsAtReceipt,
      point.monotonicFixNanos,
      point.monotonicReceivedNanos,
      point.monotonicDomainId,
      point.captureGenerationId,
      point.nativeSessionStartedAt,
      point.nativeLifecycle,
      point.samplingProfile,
      point.stepCount,
      point.qualityPolicyVersion,
      point.accepted,
      point.qualityFlags,
      point.rejectionReason,
    ].join('|');

Future<List<String>> storedValues(
  SqliteTrackRepository repository,
  String trackId,
) async =>
    <String>[
      for (final segment
          in (await repository.loadTrackBundle(trackId)).segments)
        for (final point in segment.points) valuesOf(point),
    ];

/// Puts every point and derived view of [database] back as schema 20 stored
/// them: all values in the row of the point, a row for each derived point.
Future<void> toOlderLayout(Database database) => database.transaction(
      (transaction) async {
        await transaction.execute('''
          UPDATE track_points SET
            ${<String>[
          for (final column in PointLayoutStore.movedColumns)
            '$column = (SELECT $column FROM capture_contexts '
                'WHERE id = track_points.context_id)',
        ].join(',\n')},
            activity_readings_json = (
              SELECT readings_json FROM track_point_readings AS readings
              WHERE readings.track_id = track_points.track_id
                AND readings.sequence = track_points.sequence
            ),
            context_id = NULL
          WHERE context_id IS NOT NULL
        ''');
        await transaction.delete('capture_contexts');
        await transaction.delete('track_point_readings');
        await transaction.execute('UPDATE tracks SET points_packed_at = NULL');
        for (final chunk in await transaction.rawQuery('''
          SELECT chunk.*, run.track_id FROM derived_geometry_chunks AS chunk
          JOIN derived_geometry_runs AS run ON run.id = chunk.run_id
        ''')) {
          for (final fix
              in DerivedPathCodec.decode(chunk['points']! as Uint8List)) {
            await transaction.rawInsert(
              '''
              INSERT INTO derived_geometry_points (
                run_id, source_point_id, segment_id, sequence, latitude,
                longitude, matched
              )
              SELECT ?, id, segment_id, sequence, COALESCE(?, latitude),
                     COALESCE(?, longitude), 1
              FROM track_points WHERE track_id = ? AND sequence = ?
              ''',
              <Object?>[
                chunk['run_id'],
                fix.latitude,
                fix.longitude,
                chunk['track_id'],
                fix.sequence,
              ],
            );
          }
        }
        await transaction.delete('derived_geometry_chunks');
      },
    );

/// Moves every finished route to the current layout.
Future<void> packAll(SqliteTrackRepository repository) async {
  while (true) {
    final waiting = await repository.tracksAwaitingPacking();
    if (waiting.isEmpty) return;
    for (final trackId in waiting) {
      await repository.packTrack(trackId);
    }
  }
}
