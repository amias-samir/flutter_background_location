import 'dart:convert';

import 'activity_snapshot.dart';
import 'location_sample.dart';
import 'track_segment.dart';
import 'tracker_status.dart';

abstract final class TrackPointQualityFlag {
  static const int none = 0;
  static const int poorAccuracy = 1 << 0;
  static const int implausibleSpeed = 1 << 1;
  static const int mockLocation = 1 << 2;
  static const int staleTimestamp = 1 << 3;
  static const int invalidCoordinate = 1 << 4;
  static const int largeGap = 1 << 5;
  static const int nativeTrackMismatch = 1 << 6;

  /// Quality policy 3: rejected while a stop was current. Such rejections are
  /// expected stop evidence, not a quality gap in the route.
  static const int duringStop = 1 << 7;

  /// The first fix after the phone withheld location: it was switched off, not
  /// permitted, or stopped by the battery saver. Says nothing about the fix
  /// itself.
  static const int afterCaptureBlock = 1 << 8;
}

final class TrackPoint {
  const TrackPoint({
    required this.id,
    required this.trackId,
    required this.segmentId,
    required this.sequence,
    required this.latitude,
    required this.longitude,
    required this.capturedAt,
    required this.persistedAt,
    required this.activityType,
    required this.activityConfidence,
    required this.motionState,
    required this.isMocked,
    required this.mockDetectionAvailable,
    required this.accepted,
    required this.qualityFlags,
    this.altitude,
    this.horizontalAccuracy,
    this.verticalAccuracy,
    this.speed,
    this.speedAccuracy,
    this.heading,
    this.headingAccuracy,
    this.provider,
    this.rejectionReason,
    this.mockEvidence,
    this.nativeEventId,
    this.configurationEpochId,
    this.nativeReceivedAt,
    this.providerTimeDeltaMsAtReceipt,
    this.monotonicFixNanos,
    this.monotonicReceivedNanos,
    this.monotonicDomainId,
    this.captureGenerationId,
    this.nativeSessionStartedAt,
    this.nativeLifecycle,
    this.samplingProfile,
    this.stepCount,
    this.qualityPolicyVersion,
    this.activitySource,
    this.activityRawType,
    this.activityEvidenceState = ActivityEvidenceState.unavailable,
    this.activityAge,
    this.activityProbabilities = const <TrackingActivityType, int>{},
    this.activityRecordedAt,
    this.activityReadings = const <ActivitySnapshot>[],
    this.nativeForegroundState,
    this.screenInteractive,
    this.batterySaverActive,
    this.motionEvidenceId,
    this.isProducedByAccessory,
  });

  final String id;
  final String trackId;
  final String segmentId;
  final int sequence;
  final double latitude;
  final double longitude;
  final double? altitude;
  final double? horizontalAccuracy;
  final double? verticalAccuracy;
  final double? speed;
  final double? speedAccuracy;
  final double? heading;
  final double? headingAccuracy;
  final DateTime capturedAt;
  final DateTime persistedAt;
  final TrackingActivityType activityType;
  final int activityConfidence;
  final String? activitySource;
  final String? activityRawType;
  final ActivityEvidenceState activityEvidenceState;
  final Duration? activityAge;

  /// Time of the activity reading attached to the fix (route database schema
  /// 18), so the reading can be judged again exactly as when the fix was
  /// decided. Null on older rows.
  final DateTime? activityRecordedAt;

  /// Activity readings journaled with the fix (schema 18), oldest first.
  final List<ActivitySnapshot> activityReadings;
  final Map<TrackingActivityType, int> activityProbabilities;
  final String? nativeForegroundState;
  final bool? screenInteractive;
  final bool? batterySaverActive;
  final String? motionEvidenceId;

  /// See [LocationSample.isProducedByAccessory]; null on rows stored before
  /// route database schema 21.
  final bool? isProducedByAccessory;
  final MotionState motionState;
  final String? provider;
  final bool isMocked;
  final bool mockDetectionAvailable;
  final String? mockEvidence;
  final String? nativeEventId;

  /// Immutable policy epoch used to evaluate this point, when known.
  ///
  /// Legacy evidence remains null when its stored route configuration cannot
  /// prove which policy was active.
  final String? configurationEpochId;
  final DateTime? nativeReceivedAt;
  final int? providerTimeDeltaMsAtReceipt;
  final int? monotonicFixNanos;

  /// See [LocationSample.monotonicReceivedNanos]; keep it on the device.
  final int? monotonicReceivedNanos;
  final String? monotonicDomainId;
  final String? captureGenerationId;
  final DateTime? nativeSessionStartedAt;
  final TrackerLifecycle? nativeLifecycle;
  final SamplingProfile? samplingProfile;

  /// Steps the native counter had counted since this point's capture
  /// generation began; null without a step counter or its permission.
  final int? stepCount;
  final int? qualityPolicyVersion;
  final bool accepted;
  final int qualityFlags;
  final String? rejectionReason;

  MockLocationAssessment get mockAssessment {
    if (isMocked) return MockLocationAssessment.detected;
    if (!mockDetectionAvailable) return MockLocationAssessment.unavailable;
    return MockLocationAssessment.notDetected;
  }

  /// Returns an export/map view with replacement coordinates while retaining
  /// every raw point identifier and evidence field.
  ///
  /// This does not mutate or persist the canonical raw point.
  TrackPoint withCoordinates({
    required double latitude,
    required double longitude,
  }) =>
      _copy(latitude: latitude, longitude: longitude);

  /// This fix as a view decided it, such as the fixes a route review keeps
  /// ([RouteReview]): kept fixes count as accepted, the others as rejected
  /// with [rejectionReason]. The stored fix never changes.
  TrackPoint withAcceptance({
    required bool accepted,
    String? rejectionReason,
  }) =>
      _copy(
        accepted: accepted,
        rejectionReason: accepted ? null : rejectionReason,
        replaceRejection: true,
      );

  TrackPoint _copy({
    double? latitude,
    double? longitude,
    bool? accepted,
    String? rejectionReason,
    bool replaceRejection = false,
  }) =>
      TrackPoint(
        id: id,
        trackId: trackId,
        segmentId: segmentId,
        sequence: sequence,
        latitude: latitude ?? this.latitude,
        longitude: longitude ?? this.longitude,
        altitude: altitude,
        horizontalAccuracy: horizontalAccuracy,
        verticalAccuracy: verticalAccuracy,
        speed: speed,
        speedAccuracy: speedAccuracy,
        heading: heading,
        headingAccuracy: headingAccuracy,
        capturedAt: capturedAt,
        persistedAt: persistedAt,
        activityType: activityType,
        activityConfidence: activityConfidence,
        activitySource: activitySource,
        activityRawType: activityRawType,
        activityEvidenceState: activityEvidenceState,
        activityAge: activityAge,
        activityProbabilities: activityProbabilities,
        activityRecordedAt: activityRecordedAt,
        activityReadings: activityReadings,
        nativeForegroundState: nativeForegroundState,
        screenInteractive: screenInteractive,
        batterySaverActive: batterySaverActive,
        motionEvidenceId: motionEvidenceId,
        isProducedByAccessory: isProducedByAccessory,
        motionState: motionState,
        provider: provider,
        isMocked: isMocked,
        mockDetectionAvailable: mockDetectionAvailable,
        mockEvidence: mockEvidence,
        nativeEventId: nativeEventId,
        configurationEpochId: configurationEpochId,
        nativeReceivedAt: nativeReceivedAt,
        providerTimeDeltaMsAtReceipt: providerTimeDeltaMsAtReceipt,
        monotonicFixNanos: monotonicFixNanos,
        monotonicReceivedNanos: monotonicReceivedNanos,
        monotonicDomainId: monotonicDomainId,
        captureGenerationId: captureGenerationId,
        nativeSessionStartedAt: nativeSessionStartedAt,
        nativeLifecycle: nativeLifecycle,
        samplingProfile: samplingProfile,
        stepCount: stepCount,
        qualityPolicyVersion: qualityPolicyVersion,
        accepted: accepted ?? this.accepted,
        qualityFlags: qualityFlags,
        rejectionReason:
            replaceRejection ? rejectionReason : this.rejectionReason,
      );

  factory TrackPoint.fromDatabase(Map<String, Object?> row) => TrackPoint(
        id: row['id']! as String,
        trackId: row['track_id']! as String,
        segmentId: row['segment_id']! as String,
        sequence: (row['sequence']! as num).toInt(),
        latitude: (row['latitude']! as num).toDouble(),
        longitude: (row['longitude']! as num).toDouble(),
        altitude: (row['altitude'] as num?)?.toDouble(),
        horizontalAccuracy: (row['horizontal_accuracy'] as num?)?.toDouble(),
        verticalAccuracy: (row['vertical_accuracy'] as num?)?.toDouble(),
        speed: (row['speed'] as num?)?.toDouble(),
        speedAccuracy: (row['speed_accuracy'] as num?)?.toDouble(),
        heading: (row['heading'] as num?)?.toDouble(),
        headingAccuracy: (row['heading_accuracy'] as num?)?.toDouble(),
        capturedAt: DateTime.parse(row['captured_at']! as String).toUtc(),
        persistedAt: DateTime.parse(row['persisted_at']! as String).toUtc(),
        activityType: trackingActivityTypeFromValue(row['activity_type']),
        activityConfidence: (row['activity_confidence'] as num?)?.toInt() ?? 0,
        activitySource: row['activity_source'] as String?,
        activityRawType: row['activity_raw_type'] as String?,
        activityEvidenceState: ActivityEvidenceState.values.firstWhere(
          (value) => value.name == row['activity_evidence_state'],
          orElse: () => ActivityEvidenceState.unavailable,
        ),
        activityAge: row['activity_age_ms'] == null
            ? null
            : Duration(
                milliseconds: (row['activity_age_ms']! as num).toInt(),
              ),
        activityProbabilities:
            _decodeActivityProbabilities(row['activity_probabilities_json']),
        activityRecordedAt: row['activity_recorded_at'] == null
            ? null
            : DateTime.parse(row['activity_recorded_at']! as String).toUtc(),
        activityReadings:
            _decodeActivityReadings(row['activity_readings_json']),
        nativeForegroundState: row['native_foreground_state'] as String?,
        screenInteractive: _nullableBool(row['screen_interactive']),
        batterySaverActive: _nullableBool(row['battery_saver_active']),
        motionEvidenceId: row['motion_evidence_id'] as String?,
        isProducedByAccessory: _nullableBool(row['produced_by_accessory']),
        motionState: MotionState.values.firstWhere(
          (state) => state.name == row['motion_state'],
          orElse: () => MotionState.unknown,
        ),
        provider: row['provider'] as String?,
        isMocked: row['is_mocked'] == 1,
        mockDetectionAvailable: row['mock_detection_available'] == 1,
        mockEvidence: row['mock_evidence'] as String?,
        nativeEventId: row['native_event_id'] as String?,
        configurationEpochId: row['configuration_epoch_id'] as String?,
        nativeReceivedAt: row['native_received_at'] == null
            ? null
            : DateTime.parse(row['native_received_at']! as String).toUtc(),
        providerTimeDeltaMsAtReceipt:
            (row['provider_time_delta_ms_at_receipt'] as num?)?.toInt(),
        monotonicFixNanos: (row['monotonic_fix_nanos'] as num?)?.toInt(),
        monotonicReceivedNanos:
            (row['monotonic_received_nanos'] as num?)?.toInt(),
        monotonicDomainId: row['monotonic_domain_id'] as String?,
        captureGenerationId: row['capture_generation_id'] as String?,
        nativeSessionStartedAt: row['native_session_started_at'] == null
            ? null
            : DateTime.parse(row['native_session_started_at']! as String)
                .toUtc(),
        nativeLifecycle:
            TrackerLifecycle.values.cast<TrackerLifecycle?>().firstWhere(
                  (candidate) => candidate?.name == row['native_lifecycle'],
                  orElse: () => null,
                ),
        samplingProfile:
            SamplingProfile.values.cast<SamplingProfile?>().firstWhere(
                  (candidate) => candidate?.name == row['sampling_profile'],
                  orElse: () => null,
                ),
        stepCount: (row['step_count'] as num?)?.toInt(),
        qualityPolicyVersion: (row['quality_policy_version'] as num?)?.toInt(),
        accepted: row['accepted'] == 1,
        qualityFlags: (row['quality_flags'] as num?)?.toInt() ?? 0,
        rejectionReason: row['rejection_reason'] as String?,
      );
}

Map<TrackingActivityType, int> _decodeActivityProbabilities(Object? value) {
  if (value is! String || value.isEmpty) {
    return const <TrackingActivityType, int>{};
  }
  final decoded = jsonDecode(value);
  if (decoded is! Map) return const <TrackingActivityType, int>{};
  return <TrackingActivityType, int>{
    for (final entry in decoded.entries)
      trackingActivityTypeFromValue(entry.key):
          ((entry.value as num?)?.toInt() ?? 0).clamp(0, 100),
  };
}

List<ActivitySnapshot> _decodeActivityReadings(Object? value) {
  if (value is! String || value.isEmpty) return const <ActivitySnapshot>[];
  final decoded = jsonDecode(value);
  if (decoded is! List) return const <ActivitySnapshot>[];
  return List<ActivitySnapshot>.unmodifiable(<ActivitySnapshot>[
    for (final entry in decoded)
      if (entry is Map)
        ActivitySnapshot.fromMap(entry.cast<Object?, Object?>()),
  ]);
}

bool? _nullableBool(Object? value) => switch (value) {
      1 => true,
      0 => false,
      _ => null,
    };

final class TrackSegmentWithPoints {
  const TrackSegmentWithPoints({required this.segment, required this.points});

  final TrackSegment segment;
  final List<TrackPoint> points;
}
