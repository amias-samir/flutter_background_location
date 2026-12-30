import 'dart:convert';

import 'route_recording_detail.dart';
import 'tracking_configuration_epoch.dart';
import 'tracking_continuity.dart';
import 'tracking_error.dart';

/// How suspected mock or simulated locations should affect route capture.
enum MockLocationPolicy {
  /// Store the fix normally even when mock evidence is present.
  allow,

  /// Store the fix and keep the mock assessment for later review.
  flag,

  /// Reject fixes that have mock evidence.
  reject,
}

/// Local database retention mode for completed route history.
enum TrackRecordRetentionPolicy {
  /// Delete older route history when a new route starts.
  keepLatestOnly,

  /// Keep all locally recorded routes until the app deletes them.
  keepAll,
}

/// User-declared route mode used when motion evidence is unavailable.
enum RouteCaptureIntent {
  /// Select moving/stationary behavior from available motion evidence.
  adaptive,

  /// Prefer dense walking capture when evidence is stale or ambiguous.
  walking,

  /// Prefer dense bicycle/two-wheeler capture bounds.
  cycling,

  /// Prefer vehicle-qualified moving capture bounds.
  vehicle,
}

/// Sampling fallback applied to stale platform activity evidence.
enum StaleActivityFallback {
  /// Fail open to the moving profile while actively recording.
  keepMovingProfile,

  /// Retain the current profile until fresh evidence arrives.
  preserveCurrentProfile,
}

/// Native sensor sources allowed to supplement activity and GPS evidence.
enum MotionFusionMode {
  /// Existing platform activity plus GPS displacement only.
  platformActivityOnly,

  /// Adds hardware step/pedometer and significant-motion events.
  lowPowerSensorFusion,

  /// Adds bounded accelerometer/gyro probes during ambiguous windows.
  enhancedSensorFusion,
}

/// Sampling fallback applied when the fused decision remains unknown.
enum UnknownMotionFallback {
  /// Fail open to the moving profile while actively recording.
  keepMovingProfile,

  /// Retain the current profile while evidence remains inconclusive.
  preserveCurrentProfile,
}

/// What an iPhone does after iOS ended the app, for example to free memory.
///
/// With [significantChange] iOS starts the app again in the background once
/// the phone has moved about 500 m, and the route goes on in a new segment.
/// That takes the Always permission and Background App Refresh, and after a
/// restart of the phone its first unlock. The blue location indicator stays on
/// while the app is hidden, because iOS may otherwise suspend it. With
/// [interrupted] the route waits for an explicit Resume the next time the app
/// is opened.
///
/// Swiping the app away stops the recording. iOS usually starts nothing again
/// until the user opens the app; some versions do after about 500 m. Only
/// Pause or Complete ends a recording for certain.
enum IosTerminationRecoveryMode { interrupted, significantChange }

/// A predefined sampling and native location-accuracy profile.
///
/// Select a profile with [TrackingConfig.accuracy]. Any individual sampling
/// value supplied to [TrackingConfig] overrides only that value from the
/// selected profile. [TrackingConfig.locationAccuracy] can independently
/// override the native provider accuracy without changing the intervals or
/// distance filters.
///
/// A non-adaptive [TrackingConfig.captureIntent] requests a denser moving
/// profile: a fix every 3 seconds, with [low] and [medium] also 3 metres
/// apart. Vehicle capture also uses a wider acceptance
/// envelope (35 metres for [high], 25 metres for [precised]) so usable urban
/// fixes are not discarded while the phone still aims for its best accuracy.
enum TrackingAccuracy {
  /// Uses balanced native accuracy and accepts fixes accurate to 100 metres.
  low,

  /// Uses high native accuracy and accepts fixes accurate to 60 metres.
  medium,

  /// Uses the phone's best accuracy and accepts up to 20 metres.
  high,

  /// Requests the densest navigation updates and accepts up to 15 metres.
  precised;

  /// Maximum horizontal accuracy accepted by this predefined profile.
  ///
  /// A fix reporting a larger uncertainty is rejected by validation. An
  /// explicit `TrackingConfig(maximumAcceptedAccuracyMeters: ...)` value
  /// overrides this preset value.
  double get maximumAcceptedAccuracyMeters => switch (this) {
        TrackingAccuracy.low => 100,
        TrackingAccuracy.medium => 60,
        TrackingAccuracy.high => 20,
        TrackingAccuracy.precised => 15,
      };

  /// Parses persisted/native values while accepting the grammatically common
  /// `precise` spelling as an alias for [precised].
  static TrackingAccuracy parse(
    Object? value, {
    TrackingAccuracy fallback = TrackingAccuracy.high,
  }) {
    if (value is TrackingAccuracy) return value;
    final normalized = value?.toString().trim().toLowerCase();
    if (normalized == 'precise' ||
        normalized == 'navigation' ||
        normalized == 'bestfornavigation') {
      return TrackingAccuracy.precised;
    }
    if (normalized == 'balanced' || normalized == 'nearesttenmeters') {
      return TrackingAccuracy.medium;
    }
    if (normalized == 'lowpower' || normalized == 'hundredmeters') {
      return TrackingAccuracy.low;
    }
    if (normalized == 'best') return TrackingAccuracy.high;
    return TrackingAccuracy.values.firstWhere(
      (candidate) => candidate.name == normalized,
      orElse: () => fallback,
    );
  }
}

/// Fully resolved sampling and validation values for an accuracy profile.
final class ResolvedTrackingAccuracy {
  const ResolvedTrackingAccuracy({
    required this.movingInterval,
    required this.distanceFilterMeters,
    required this.locationAccuracy,
    required this.stationaryInterval,
    required this.stationaryDistanceFilterMeters,
    required this.maximumAcceptedAccuracyMeters,
  });

  final Duration movingInterval;
  final int distanceFilterMeters;
  final TrackingAccuracy locationAccuracy;
  final Duration stationaryInterval;
  final int stationaryDistanceFilterMeters;
  final double maximumAcceptedAccuracyMeters;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResolvedTrackingAccuracy &&
          movingInterval == other.movingInterval &&
          distanceFilterMeters == other.distanceFilterMeters &&
          locationAccuracy == other.locationAccuracy &&
          stationaryInterval == other.stationaryInterval &&
          stationaryDistanceFilterMeters ==
              other.stationaryDistanceFilterMeters &&
          maximumAcceptedAccuracyMeters == other.maximumAcceptedAccuracyMeters;

  @override
  int get hashCode => Object.hash(
        movingInterval,
        distanceFilterMeters,
        locationAccuracy,
        stationaryInterval,
        stationaryDistanceFilterMeters,
        maximumAcceptedAccuracyMeters,
      );
}

/// Sampling, validation, and battery policy for a tracking session.
final class TrackingConfig {
  /// The [maximumAcceptedAccuracyMeters] that [accuracy]'s preset resolves for
  /// [captureIntent] when the host sets none. Quality policy 4 uses the
  /// vehicle value while an adaptive route is riding.
  static double defaultMaximumAcceptedAccuracyMeters(
    TrackingAccuracy accuracy,
    RouteCaptureIntent captureIntent,
  ) =>
      // Keep in step with the constructor's const resolution.
      captureIntent == RouteCaptureIntent.vehicle
          ? switch (accuracy) {
              TrackingAccuracy.low => 100,
              TrackingAccuracy.medium => 75,
              TrackingAccuracy.precised => 25,
              TrackingAccuracy.high => 35,
            }
          : switch (accuracy) {
              TrackingAccuracy.low => 100,
              TrackingAccuracy.medium => 60,
              TrackingAccuracy.precised => 15,
              TrackingAccuracy.high => 20,
            };

  /// Creates a configuration whose unset sampling values come from
  /// [accuracy]'s preset.
  ///
  /// New configurations use the current motion and sampling policies; see
  /// [motionPolicyVersion] and [samplingPolicyVersion].
  const TrackingConfig({
    TrackingAccuracy accuracy = TrackingAccuracy.high,
    TrackingAccuracy? locationAccuracy,
    TrackingAccuracy? stationaryLocationAccuracy,
    int? movingDistanceFilterMeters,
    Duration? movingInterval,
    int? stationaryDistanceFilterMeters,
    Duration? stationaryInterval,
    double? maximumAcceptedAccuracyMeters,
    double? turnCaptureDegrees,
    double maximumPlausibleSpeedMetersPerSecond = 70,
    Duration stationaryConfirmationDuration = const Duration(seconds: 90),
    Duration minimumStopDuration = const Duration(minutes: 5),
    double stationaryProbeDisplacementMeters = 30,
    int stationaryConfidenceThreshold = 75,
    int movingConfidenceThreshold = 60,
    int movingConfirmationCount = 1,
    Duration activityRecognitionInterval = const Duration(seconds: 5),
    RouteCaptureIntent captureIntent = RouteCaptureIntent.adaptive,
    Duration activityFreshnessThreshold = const Duration(seconds: 30),
    StaleActivityFallback staleActivityFallback =
        StaleActivityFallback.keepMovingProfile,
    MotionFusionMode motionFusionMode = MotionFusionMode.platformActivityOnly,
    UnknownMotionFallback unknownMotionFallback =
        UnknownMotionFallback.keepMovingProfile,
    Duration motionEvidenceFreshness = const Duration(seconds: 30),
    Duration sensorProbeDuration = const Duration(seconds: 4),
    Duration sensorProbeCooldown = const Duration(seconds: 20),
    Duration sensorProbeMaximumDurationPerHour = const Duration(minutes: 3),
    MockLocationPolicy mockLocationPolicy = MockLocationPolicy.flag,
    int batchPointCount = 25,
    Duration batchMaxAge = const Duration(minutes: 2),
    Duration? largeGapThreshold,
    Duration? maximumProviderFixAge,
    Duration callbackHealthWarningThreshold = const Duration(minutes: 2),
    Duration? acceptedGeometryGapThreshold,
    TrackingContinuityPolicy continuityPolicy =
        TrackingContinuityPolicy.conservative,
    Duration? firstFixTimeout,
    String androidNotificationTitle = 'Location tracking active',
    String androidNotificationText = 'Recording your route',
    String? androidNotificationPauseLabel,
    String? androidNotificationStopLabel,
    IosTerminationRecoveryMode iosTerminationRecoveryMode =
        IosTerminationRecoveryMode.significantChange,
  }) : this._resolve(
          accuracy: accuracy,
          locationAccuracy: locationAccuracy,
          stationaryLocationAccuracy: stationaryLocationAccuracy,
          movingDistanceFilterMeters: movingDistanceFilterMeters,
          movingInterval: movingInterval,
          stationaryDistanceFilterMeters: stationaryDistanceFilterMeters,
          stationaryInterval: stationaryInterval,
          maximumAcceptedAccuracyMeters: maximumAcceptedAccuracyMeters,
          turnCaptureDegrees: turnCaptureDegrees,
          maximumPlausibleSpeedMetersPerSecond:
              maximumPlausibleSpeedMetersPerSecond,
          stationaryConfirmationDuration: stationaryConfirmationDuration,
          minimumStopDuration: minimumStopDuration,
          stationaryProbeDisplacementMeters: stationaryProbeDisplacementMeters,
          stationaryConfidenceThreshold: stationaryConfidenceThreshold,
          movingConfidenceThreshold: movingConfidenceThreshold,
          movingConfirmationCount: movingConfirmationCount,
          activityRecognitionInterval: activityRecognitionInterval,
          captureIntent: captureIntent,
          activityFreshnessThreshold: activityFreshnessThreshold,
          staleActivityFallback: staleActivityFallback,
          motionFusionMode: motionFusionMode,
          unknownMotionFallback: unknownMotionFallback,
          motionEvidenceFreshness: motionEvidenceFreshness,
          sensorProbeDuration: sensorProbeDuration,
          sensorProbeCooldown: sensorProbeCooldown,
          sensorProbeMaximumDurationPerHour: sensorProbeMaximumDurationPerHour,
          mockLocationPolicy: mockLocationPolicy,
          batchPointCount: batchPointCount,
          batchMaxAge: batchMaxAge,
          largeGapThreshold: largeGapThreshold,
          maximumProviderFixAge: maximumProviderFixAge,
          callbackHealthWarningThreshold: callbackHealthWarningThreshold,
          acceptedGeometryGapThreshold: acceptedGeometryGapThreshold,
          continuityPolicy: continuityPolicy,
          firstFixTimeout: firstFixTimeout,
          androidNotificationTitle: androidNotificationTitle,
          androidNotificationText: androidNotificationText,
          androidNotificationPauseLabel: androidNotificationPauseLabel,
          androidNotificationStopLabel: androidNotificationStopLabel,
          iosTerminationRecoveryMode: iosTerminationRecoveryMode,
          motionPolicyVersion: TrackingPolicyVersions.motionPolicy,
          samplingPolicyVersion: TrackingPolicyVersions.samplingPolicy,
        );

  const TrackingConfig._resolve({
    required this.accuracy,
    required TrackingAccuracy? locationAccuracy,
    required TrackingAccuracy? stationaryLocationAccuracy,
    required int? movingDistanceFilterMeters,
    required Duration? movingInterval,
    required int? stationaryDistanceFilterMeters,
    required Duration? stationaryInterval,
    required double? maximumAcceptedAccuracyMeters,
    required double? turnCaptureDegrees,
    required this.maximumPlausibleSpeedMetersPerSecond,
    required this.stationaryConfirmationDuration,
    required this.minimumStopDuration,
    required this.stationaryProbeDisplacementMeters,
    required this.stationaryConfidenceThreshold,
    required this.movingConfidenceThreshold,
    required this.movingConfirmationCount,
    required this.activityRecognitionInterval,
    required this.captureIntent,
    required this.activityFreshnessThreshold,
    required this.staleActivityFallback,
    required this.motionFusionMode,
    required this.unknownMotionFallback,
    required this.motionEvidenceFreshness,
    required this.sensorProbeDuration,
    required this.sensorProbeCooldown,
    required this.sensorProbeMaximumDurationPerHour,
    required this.mockLocationPolicy,
    required this.batchPointCount,
    required this.batchMaxAge,
    required Duration? largeGapThreshold,
    required Duration? maximumProviderFixAge,
    required this.callbackHealthWarningThreshold,
    required Duration? acceptedGeometryGapThreshold,
    required this.continuityPolicy,
    required Duration? firstFixTimeout,
    required this.androidNotificationTitle,
    required this.androidNotificationText,
    required this.androidNotificationPauseLabel,
    required this.androidNotificationStopLabel,
    required this.iosTerminationRecoveryMode,
    required this.motionPolicyVersion,
    required this.samplingPolicyVersion,
  })  : firstFixTimeout = firstFixTimeout ??
            (accuracy == TrackingAccuracy.low
                ? const Duration(minutes: 2)
                : accuracy == TrackingAccuracy.medium
                    ? const Duration(seconds: 90)
                    : accuracy == TrackingAccuracy.precised
                        ? const Duration(seconds: 30)
                        : const Duration(seconds: 45)),
        locationAccuracy = locationAccuracy ??
            (accuracy == TrackingAccuracy.low
                ? TrackingAccuracy.medium
                : accuracy == TrackingAccuracy.medium
                    ? TrackingAccuracy.high
                    : TrackingAccuracy.precised),
        stationaryLocationAccuracy = stationaryLocationAccuracy ??
            locationAccuracy ??
            (accuracy == TrackingAccuracy.low
                ? TrackingAccuracy.medium
                : accuracy == TrackingAccuracy.medium
                    ? TrackingAccuracy.high
                    : TrackingAccuracy.precised),
        movingDistanceFilterMeters = movingDistanceFilterMeters ??
            (captureIntent == RouteCaptureIntent.walking ||
                    captureIntent == RouteCaptureIntent.cycling ||
                    captureIntent == RouteCaptureIntent.vehicle
                ? 3
                : accuracy == TrackingAccuracy.low
                    ? 20
                    : accuracy == TrackingAccuracy.medium
                        ? 10
                        : accuracy == TrackingAccuracy.precised
                            ? 3
                            : 5),
        movingInterval = movingInterval ??
            (captureIntent == RouteCaptureIntent.walking ||
                    captureIntent == RouteCaptureIntent.cycling ||
                    captureIntent == RouteCaptureIntent.vehicle
                ? const Duration(seconds: 3)
                : accuracy == TrackingAccuracy.low
                    ? const Duration(seconds: 20)
                    : accuracy == TrackingAccuracy.medium
                        ? const Duration(seconds: 10)
                        : accuracy == TrackingAccuracy.precised
                            ? const Duration(seconds: 3)
                            : const Duration(seconds: 5)),
        stationaryDistanceFilterMeters = stationaryDistanceFilterMeters ??
            (accuracy == TrackingAccuracy.low
                ? 75
                : accuracy == TrackingAccuracy.medium
                    ? 50
                    : 10),
        stationaryInterval = stationaryInterval ??
            (accuracy == TrackingAccuracy.low
                ? const Duration(minutes: 2)
                : accuracy == TrackingAccuracy.medium
                    ? const Duration(minutes: 1)
                    : const Duration(seconds: 15)),
        maximumAcceptedAccuracyMeters = maximumAcceptedAccuracyMeters ??
            (captureIntent == RouteCaptureIntent.vehicle
                ? (accuracy == TrackingAccuracy.low
                    ? 100
                    : accuracy == TrackingAccuracy.medium
                        ? 75
                        : accuracy == TrackingAccuracy.precised
                            ? 25
                            : 35)
                : accuracy == TrackingAccuracy.low
                    ? 100
                    : accuracy == TrackingAccuracy.medium
                        ? 60
                        : accuracy == TrackingAccuracy.precised
                            ? 15
                            : 20),
        turnCaptureDegrees = turnCaptureDegrees ??
            (accuracy == TrackingAccuracy.high ||
                    accuracy == TrackingAccuracy.precised
                ? 45
                : 0),
        maximumProviderFixAge = maximumProviderFixAge ??
            largeGapThreshold ??
            const Duration(minutes: 5),
        acceptedGeometryGapThreshold = acceptedGeometryGapThreshold ??
            largeGapThreshold ??
            const Duration(minutes: 5),
        assert(movingDistanceFilterMeters == null ||
            movingDistanceFilterMeters >= 0),
        assert(stationaryDistanceFilterMeters == null ||
            stationaryDistanceFilterMeters >= 0),
        assert(maximumAcceptedAccuracyMeters == null ||
            maximumAcceptedAccuracyMeters > 0),
        assert(turnCaptureDegrees == null ||
            (turnCaptureDegrees >= 0 && turnCaptureDegrees <= 180)),
        assert(maximumPlausibleSpeedMetersPerSecond > 0),
        assert(stationaryProbeDisplacementMeters >= 0),
        assert(stationaryConfidenceThreshold >= 0 &&
            stationaryConfidenceThreshold <= 100),
        assert(
            movingConfidenceThreshold >= 0 && movingConfidenceThreshold <= 100),
        assert(movingConfirmationCount > 0),
        assert(batchPointCount > 0);

  /// The profile from which unset sampling values are resolved.
  final TrackingAccuracy accuracy;

  /// The native provider accuracy, independently overridable from [accuracy].
  final TrackingAccuracy locationAccuracy;

  /// Core Location accuracy used after the stationary transition.
  ///
  /// By default this matches [locationAccuracy], so a high/precised session
  /// does not silently request fixes looser than its acceptance policy.
  final TrackingAccuracy stationaryLocationAccuracy;

  /// How far a moving route goes before [TrackingAccuracy.low] and
  /// [TrackingAccuracy.medium] record the next fix.
  ///
  /// [TrackingAccuracy.high] and [TrackingAccuracy.precised] record one fix
  /// per [movingInterval], whatever the distance: set a longer interval there
  /// to get fewer points. For them this is only how far a turn must lie from
  /// the last fix ([turnCaptureDegrees]).
  final int movingDistanceFilterMeters;

  /// Requested provider interval while the route is moving.
  final Duration movingInterval;

  /// Minimum displacement requested in the adaptive stationary profile.
  final int stationaryDistanceFilterMeters;

  /// Requested provider interval in the adaptive stationary profile.
  final Duration stationaryInterval;

  /// Largest reported horizontal uncertainty accepted into route geometry.
  ///
  /// This filters fixes; it does not force the operating system to produce a
  /// fix this accurate. Vehicle intent deliberately defaults to 35 metres for
  /// [TrackingAccuracy.high] and 25 metres for [TrackingAccuracy.precised] to
  /// retain useful pocket/urban fixes and reduce visible gaps.
  final double maximumAcceptedAccuracyMeters;

  /// Point-to-point speed above which a fix is flagged
  /// [TrackPointQualityFlag.implausibleSpeed] and left out of the route's
  /// maximum speed. It never rejects a fix: the quality policy judges outliers
  /// from the fix's own speed, accuracy and the route before it.
  final double maximumPlausibleSpeedMetersPerSecond;

  /// Time a route must look stationary before adaptive mode relaxes sampling.
  final Duration stationaryConfirmationDuration;

  /// Displacement used to probe whether a stationary route has moved again.
  final double stationaryProbeDisplacementMeters;

  /// Course change, in degrees, at which a moving route records a fix between
  /// its regular ones, so junctions and hairpins are not cut; 0 turns it off.
  ///
  /// A fix moving at least 3 m/s with a reliable course that has turned this
  /// far since the last recorded fix is recorded at once. The High and
  /// Precised presets use 45°; Medium and Low leave it off. The phone then
  /// delivers a fix every second while moving, on Android batched up to
  /// [movingInterval] where the device supports it, and only the regular and
  /// turning ones are recorded.
  final double turnCaptureDegrees;

  /// Minimum stationary or confined-dwell duration required to record a stop.
  /// Defaults to five minutes. This does not control native sampling cadence.
  final Duration minimumStopDuration;

  /// Minimum platform confidence required to accept stationary evidence.
  final int stationaryConfidenceThreshold;

  /// Minimum platform confidence required to accept moving evidence.
  final int movingConfidenceThreshold;

  /// Number of moving decisions required before returning to moving sampling.
  final int movingConfirmationCount;

  /// Requested interval for platform activity-recognition updates.
  final Duration activityRecognitionInterval;

  /// Expected movement type used when motion evidence is stale or unknown.
  final RouteCaptureIntent captureIntent;

  /// Maximum age of activity evidence before [staleActivityFallback] applies.
  final Duration activityFreshnessThreshold;

  /// Fallback strategy for stale platform activity evidence.
  final StaleActivityFallback staleActivityFallback;

  /// Optional sensor-fusion mode used to supplement activity and GPS evidence.
  final MotionFusionMode motionFusionMode;

  /// Fallback strategy when fused motion evidence remains unknown.
  final UnknownMotionFallback unknownMotionFallback;

  /// Maximum age of sensor-fusion evidence before it is considered stale.
  final Duration motionEvidenceFreshness;

  /// Maximum length of one enhanced accelerometer/gyro ambiguity probe.
  final Duration sensorProbeDuration;

  /// Minimum delay between enhanced sensor probes.
  final Duration sensorProbeCooldown;

  /// Maximum cumulative enhanced-sensor probe time in each rolling hour.
  final Duration sensorProbeMaximumDurationPerHour;

  /// Mock-location handling policy for incoming native fixes.
  final MockLocationPolicy mockLocationPolicy;

  /// Accepted points per host upload batch; crossing a multiple triggers an
  /// upload. Points are always committed to the route database one by one.
  final int batchPointCount;

  /// Longest an accepted point waits for a host upload batch.
  final Duration batchMaxAge;

  /// Maximum provider fix age accepted at native receipt.
  final Duration maximumProviderFixAge;

  /// Callback silence after which health may be reported as degraded.
  final Duration callbackHealthWarningThreshold;

  /// Accepted-anchor gap that should create durable diagnostic evidence.
  ///
  /// Exceeding this value is not by itself proof of an interruption.
  final Duration acceptedGeometryGapThreshold;

  /// Fallback used when capture continuity evidence is incomplete.
  final TrackingContinuityPolicy continuityPolicy;

  /// Legacy alias for [acceptedGeometryGapThreshold].
  @Deprecated(
    'Use maximumProviderFixAge and acceptedGeometryGapThreshold independently.',
  )
  Duration get largeGapThreshold => acceptedGeometryGapThreshold;

  /// Time allowed for the first usable fix before readiness/health degrades.
  final Duration firstFixTimeout;

  /// Android foreground-service notification title.
  final String androidNotificationTitle;

  /// Android foreground-service notification body text.
  final String androidNotificationText;

  /// Text of the Android notification's Pause button; null shows "Pause".
  final String? androidNotificationPauseLabel;

  /// Text of the Android notification's Stop button. Null names it by what
  /// it does: "Finish" for a route started on its own, which it completes,
  /// and "End day" during a multi-day Trip, where it ends the day and leaves
  /// the Trip open. A text of your own is shown for both.
  ///
  /// To translate the two names, declare the Android strings
  /// `flutter_background_location_finish` and
  /// `flutter_background_location_end_day` in your app. On a locked phone
  /// the button asks for the unlock first (Android 12 and later).
  final String? androidNotificationStopLabel;

  /// What an iPhone does after iOS ended the app. A configuration this
  /// package stored before 2.0.0 without a value keeps
  /// [IosTerminationRecoveryMode.interrupted].
  final IosTerminationRecoveryMode iosTerminationRecoveryMode;

  /// Version of the moving/stationary state machine native code applies.
  ///
  /// The package sets this; hosts don't. New configurations, including maps
  /// decoded by [TrackingConfig.fromMap] without the key, use
  /// [TrackingPolicyVersions.motionPolicy]. A configuration the package
  /// persisted before the key existed keeps
  /// [TrackingPolicyVersions.legacyMotionPolicy], so a route that was
  /// recording across an upgrade is never reinterpreted.
  final int motionPolicyVersion;

  /// Version of how native capture picks the fixes it records.
  ///
  /// Version 2 records one fix per [movingInterval], or a turn, from an
  /// unfiltered 1 Hz stream in the High and Precised moving profile, whatever
  /// the distance moved, so walking, standing and driving record at the same
  /// cadence on Android and iOS. Version 1 also waited for
  /// [movingDistanceFilterMeters] of movement. Version 3 records moving
  /// stretches like version 2 and uses less energy at stops
  /// ([TrackingPolicyVersions.samplingPolicy]).
  ///
  /// The package sets this like [motionPolicyVersion]: new configurations use
  /// [TrackingPolicyVersions.samplingPolicy], and a configuration persisted
  /// before the key existed keeps
  /// [TrackingPolicyVersions.legacySamplingPolicy].
  final int samplingPolicyVersion;

  ResolvedTrackingAccuracy get resolvedAccuracy => ResolvedTrackingAccuracy(
        movingInterval: movingInterval,
        distanceFilterMeters: movingDistanceFilterMeters,
        locationAccuracy: locationAccuracy,
        stationaryInterval: stationaryInterval,
        stationaryDistanceFilterMeters: stationaryDistanceFilterMeters,
        maximumAcceptedAccuracyMeters: maximumAcceptedAccuracyMeters,
      );

  TrackingConfig copyWith({
    TrackingAccuracy? accuracy,
    TrackingAccuracy? locationAccuracy,
    TrackingAccuracy? stationaryLocationAccuracy,
    int? movingDistanceFilterMeters,
    Duration? movingInterval,
    int? stationaryDistanceFilterMeters,
    Duration? stationaryInterval,
    double? maximumAcceptedAccuracyMeters,
    double? turnCaptureDegrees,
    double? maximumPlausibleSpeedMetersPerSecond,
    Duration? stationaryConfirmationDuration,
    Duration? minimumStopDuration,
    double? stationaryProbeDisplacementMeters,
    int? stationaryConfidenceThreshold,
    int? movingConfidenceThreshold,
    int? movingConfirmationCount,
    Duration? activityRecognitionInterval,
    RouteCaptureIntent? captureIntent,
    Duration? activityFreshnessThreshold,
    StaleActivityFallback? staleActivityFallback,
    MotionFusionMode? motionFusionMode,
    UnknownMotionFallback? unknownMotionFallback,
    Duration? motionEvidenceFreshness,
    Duration? sensorProbeDuration,
    Duration? sensorProbeCooldown,
    Duration? sensorProbeMaximumDurationPerHour,
    MockLocationPolicy? mockLocationPolicy,
    int? batchPointCount,
    Duration? batchMaxAge,
    Duration? largeGapThreshold,
    Duration? maximumProviderFixAge,
    Duration? callbackHealthWarningThreshold,
    Duration? acceptedGeometryGapThreshold,
    TrackingContinuityPolicy? continuityPolicy,
    Duration? firstFixTimeout,
    String? androidNotificationTitle,
    String? androidNotificationText,
    String? androidNotificationPauseLabel,
    String? androidNotificationStopLabel,
    IosTerminationRecoveryMode? iosTerminationRecoveryMode,
  }) =>
      TrackingConfig._resolve(
        accuracy: accuracy ?? this.accuracy,
        locationAccuracy: locationAccuracy ?? this.locationAccuracy,
        stationaryLocationAccuracy:
            stationaryLocationAccuracy ?? this.stationaryLocationAccuracy,
        movingDistanceFilterMeters:
            movingDistanceFilterMeters ?? this.movingDistanceFilterMeters,
        movingInterval: movingInterval ?? this.movingInterval,
        stationaryDistanceFilterMeters: stationaryDistanceFilterMeters ??
            this.stationaryDistanceFilterMeters,
        stationaryInterval: stationaryInterval ?? this.stationaryInterval,
        maximumAcceptedAccuracyMeters:
            maximumAcceptedAccuracyMeters ?? this.maximumAcceptedAccuracyMeters,
        turnCaptureDegrees: turnCaptureDegrees ?? this.turnCaptureDegrees,
        maximumPlausibleSpeedMetersPerSecond:
            maximumPlausibleSpeedMetersPerSecond ??
                this.maximumPlausibleSpeedMetersPerSecond,
        stationaryConfirmationDuration: stationaryConfirmationDuration ??
            this.stationaryConfirmationDuration,
        minimumStopDuration: minimumStopDuration ?? this.minimumStopDuration,
        stationaryProbeDisplacementMeters: stationaryProbeDisplacementMeters ??
            this.stationaryProbeDisplacementMeters,
        stationaryConfidenceThreshold:
            stationaryConfidenceThreshold ?? this.stationaryConfidenceThreshold,
        movingConfidenceThreshold:
            movingConfidenceThreshold ?? this.movingConfidenceThreshold,
        movingConfirmationCount:
            movingConfirmationCount ?? this.movingConfirmationCount,
        activityRecognitionInterval:
            activityRecognitionInterval ?? this.activityRecognitionInterval,
        captureIntent: captureIntent ?? this.captureIntent,
        activityFreshnessThreshold:
            activityFreshnessThreshold ?? this.activityFreshnessThreshold,
        staleActivityFallback:
            staleActivityFallback ?? this.staleActivityFallback,
        motionFusionMode: motionFusionMode ?? this.motionFusionMode,
        unknownMotionFallback:
            unknownMotionFallback ?? this.unknownMotionFallback,
        motionEvidenceFreshness:
            motionEvidenceFreshness ?? this.motionEvidenceFreshness,
        sensorProbeDuration: sensorProbeDuration ?? this.sensorProbeDuration,
        sensorProbeCooldown: sensorProbeCooldown ?? this.sensorProbeCooldown,
        sensorProbeMaximumDurationPerHour: sensorProbeMaximumDurationPerHour ??
            this.sensorProbeMaximumDurationPerHour,
        mockLocationPolicy: mockLocationPolicy ?? this.mockLocationPolicy,
        batchPointCount: batchPointCount ?? this.batchPointCount,
        batchMaxAge: batchMaxAge ?? this.batchMaxAge,
        largeGapThreshold: null,
        maximumProviderFixAge:
            maximumProviderFixAge ?? this.maximumProviderFixAge,
        callbackHealthWarningThreshold: callbackHealthWarningThreshold ??
            this.callbackHealthWarningThreshold,
        acceptedGeometryGapThreshold: acceptedGeometryGapThreshold ??
            largeGapThreshold ??
            this.acceptedGeometryGapThreshold,
        continuityPolicy: continuityPolicy ?? this.continuityPolicy,
        firstFixTimeout: firstFixTimeout ?? this.firstFixTimeout,
        androidNotificationTitle:
            androidNotificationTitle ?? this.androidNotificationTitle,
        androidNotificationText:
            androidNotificationText ?? this.androidNotificationText,
        androidNotificationPauseLabel:
            androidNotificationPauseLabel ?? this.androidNotificationPauseLabel,
        androidNotificationStopLabel:
            androidNotificationStopLabel ?? this.androidNotificationStopLabel,
        iosTerminationRecoveryMode:
            iosTerminationRecoveryMode ?? this.iosTerminationRecoveryMode,
        motionPolicyVersion: motionPolicyVersion,
        samplingPolicyVersion: samplingPolicyVersion,
      );

  /// This configuration with [accuracy]'s preset values; everything else is
  /// kept.
  ///
  /// A preset derives the location accuracy levels, the moving and stationary
  /// intervals and distance filters, the accepted-accuracy limit, turn
  /// capture, and the first-fix timeout. Those take [accuracy]'s defaults for this
  /// configuration's [captureIntent]. Capture intent, motion fusion,
  /// notifications, and every other policy field are unchanged.
  TrackingConfig withPreset(TrackingAccuracy accuracy) {
    final preset = TrackingConfig(
      accuracy: accuracy,
      captureIntent: captureIntent,
    );
    return copyWith(
      accuracy: accuracy,
      locationAccuracy: preset.locationAccuracy,
      stationaryLocationAccuracy: preset.stationaryLocationAccuracy,
      movingDistanceFilterMeters: preset.movingDistanceFilterMeters,
      movingInterval: preset.movingInterval,
      stationaryDistanceFilterMeters: preset.stationaryDistanceFilterMeters,
      stationaryInterval: preset.stationaryInterval,
      maximumAcceptedAccuracyMeters: preset.maximumAcceptedAccuracyMeters,
      turnCaptureDegrees: preset.turnCaptureDegrees,
      firstFixTimeout: preset.firstFixTimeout,
    );
  }

  void validate({String context = 'TrackingConfig'}) {
    final errors = <String>[];
    if (movingDistanceFilterMeters < 0) {
      errors.add('movingDistanceFilterMeters must be zero or greater');
    }
    if (stationaryDistanceFilterMeters < 0) {
      errors.add('stationaryDistanceFilterMeters must be zero or greater');
    }
    _positiveDuration(errors, 'movingInterval', movingInterval);
    _positiveDuration(errors, 'stationaryInterval', stationaryInterval);
    if (minimumStopDuration.inMilliseconds <= 0) {
      errors.add('minimumStopDuration must be at least one millisecond');
    }
    _positiveDuration(
      errors,
      'stationaryConfirmationDuration',
      stationaryConfirmationDuration,
    );
    _positiveDuration(
      errors,
      'activityRecognitionInterval',
      activityRecognitionInterval,
    );
    _positiveDuration(
      errors,
      'activityFreshnessThreshold',
      activityFreshnessThreshold,
    );
    _positiveDuration(
      errors,
      'motionEvidenceFreshness',
      motionEvidenceFreshness,
    );
    _positiveDuration(errors, 'sensorProbeDuration', sensorProbeDuration);
    _positiveDuration(errors, 'sensorProbeCooldown', sensorProbeCooldown);
    _positiveDuration(
      errors,
      'sensorProbeMaximumDurationPerHour',
      sensorProbeMaximumDurationPerHour,
    );
    if (sensorProbeMaximumDurationPerHour > const Duration(hours: 1)) {
      errors.add('sensorProbeMaximumDurationPerHour must not exceed one hour');
    }
    _positiveDuration(errors, 'batchMaxAge', batchMaxAge);
    _positiveDuration(errors, 'maximumProviderFixAge', maximumProviderFixAge);
    _positiveDuration(
      errors,
      'callbackHealthWarningThreshold',
      callbackHealthWarningThreshold,
    );
    _positiveDuration(
      errors,
      'acceptedGeometryGapThreshold',
      acceptedGeometryGapThreshold,
    );
    _positiveDuration(errors, 'firstFixTimeout', firstFixTimeout);
    _positiveFiniteDouble(
      errors,
      'maximumAcceptedAccuracyMeters',
      maximumAcceptedAccuracyMeters,
    );
    _positiveFiniteDouble(
      errors,
      'maximumPlausibleSpeedMetersPerSecond',
      maximumPlausibleSpeedMetersPerSecond,
    );
    if (!stationaryProbeDisplacementMeters.isFinite ||
        stationaryProbeDisplacementMeters < 0) {
      errors.add('stationaryProbeDisplacementMeters must be finite and >= 0');
    }
    if (!turnCaptureDegrees.isFinite ||
        turnCaptureDegrees < 0 ||
        turnCaptureDegrees > 180) {
      errors.add('turnCaptureDegrees must be between 0 and 180');
    }
    _percent(
        errors, 'stationaryConfidenceThreshold', stationaryConfidenceThreshold);
    _percent(errors, 'movingConfidenceThreshold', movingConfidenceThreshold);
    if (movingConfirmationCount <= 0) {
      errors.add('movingConfirmationCount must be greater than zero');
    }
    if (batchPointCount <= 0) {
      errors.add('batchPointCount must be greater than zero');
    }
    if (androidNotificationTitle.trim().isEmpty) {
      errors.add('androidNotificationTitle must not be empty');
    }
    if (androidNotificationText.trim().isEmpty) {
      errors.add('androidNotificationText must not be empty');
    }
    if (androidNotificationPauseLabel?.trim().isEmpty ?? false) {
      errors.add('androidNotificationPauseLabel must not be empty');
    }
    if (androidNotificationStopLabel?.trim().isEmpty ?? false) {
      errors.add('androidNotificationStopLabel must not be empty');
    }
    if (errors.isEmpty) return;
    throw TrackingConfigurationException(
      code: 'invalid_configuration',
      message: '$context is invalid: ${errors.join('; ')}.',
    );
  }

  Map<String, Object?> toMap() => <String, Object?>{
        'accuracy': accuracy.name,
        'desiredAccuracy': locationAccuracy.name,
        'stationaryDesiredAccuracy': stationaryLocationAccuracy.name,
        'movingDistanceFilterMeters': movingDistanceFilterMeters,
        'movingIntervalMs': movingInterval.inMilliseconds,
        'stationaryDistanceFilterMeters': stationaryDistanceFilterMeters,
        'stationaryIntervalMs': stationaryInterval.inMilliseconds,
        'maximumAcceptedAccuracyMeters': maximumAcceptedAccuracyMeters,
        'maximumPlausibleSpeedMetersPerSecond':
            maximumPlausibleSpeedMetersPerSecond,
        'stationaryConfirmationMs':
            stationaryConfirmationDuration.inMilliseconds,
        'minimumStopDurationMs': minimumStopDuration.inMilliseconds,
        'stationaryProbeDisplacementMeters': stationaryProbeDisplacementMeters,
        'turnCaptureDegrees': turnCaptureDegrees,
        'stationaryConfidenceThreshold': stationaryConfidenceThreshold,
        'movingConfidenceThreshold': movingConfidenceThreshold,
        'movingConfirmationCount': movingConfirmationCount,
        'activityRecognitionIntervalMs':
            activityRecognitionInterval.inMilliseconds,
        'captureIntent': captureIntent.name,
        'activityFreshnessThresholdMs':
            activityFreshnessThreshold.inMilliseconds,
        'staleActivityFallback': staleActivityFallback.name,
        'motionFusionMode': motionFusionMode.name,
        'unknownMotionFallback': unknownMotionFallback.name,
        'motionEvidenceFreshnessMs': motionEvidenceFreshness.inMilliseconds,
        'sensorProbeDurationMs': sensorProbeDuration.inMilliseconds,
        'sensorProbeCooldownMs': sensorProbeCooldown.inMilliseconds,
        'sensorProbeMaximumDurationPerHourMs':
            sensorProbeMaximumDurationPerHour.inMilliseconds,
        'mockLocationPolicy': mockLocationPolicy.name,
        'batchPointCount': batchPointCount,
        'batchMaxAgeMs': batchMaxAge.inMilliseconds,
        // Keep the legacy key in resolved epoch JSON for older native/custom
        // consumers while persisting the independent policy values as well.
        'largeGapThresholdMs': acceptedGeometryGapThreshold.inMilliseconds,
        'maximumProviderFixAgeMs': maximumProviderFixAge.inMilliseconds,
        'callbackHealthWarningThresholdMs':
            callbackHealthWarningThreshold.inMilliseconds,
        'acceptedGeometryGapThresholdMs':
            acceptedGeometryGapThreshold.inMilliseconds,
        'continuityPolicy': continuityPolicy.name,
        'firstFixTimeoutMs': firstFixTimeout.inMilliseconds,
        'notificationTitle': androidNotificationTitle,
        'notificationText': androidNotificationText,
        if (androidNotificationPauseLabel case final label?)
          'notificationPauseLabel': label,
        if (androidNotificationStopLabel case final label?)
          'notificationStopLabel': label,
        'iosTerminationRecoveryMode': iosTerminationRecoveryMode.name,
        'motionPolicyVersion': motionPolicyVersion,
        'samplingPolicyVersion': samplingPolicyVersion,
      };

  String toJson() => jsonEncode(toMap());

  factory TrackingConfig.fromMap(Map<String, Object?> map) {
    int? integer(String key) => (map[key] as num?)?.toInt();
    double? decimal(String key) => (map[key] as num?)?.toDouble();
    Duration? duration(String key) {
      final milliseconds = integer(key);
      return milliseconds == null ? null : Duration(milliseconds: milliseconds);
    }

    final accuracy = TrackingAccuracy.parse(
      map['accuracy'] ?? map['trackingAccuracy'],
    );

    return TrackingConfig._resolve(
      accuracy: accuracy,
      locationAccuracy: map.containsKey('desiredAccuracy')
          ? TrackingAccuracy.parse(
              map['desiredAccuracy'],
              fallback: accuracy,
            )
          : null,
      stationaryLocationAccuracy: map.containsKey('stationaryDesiredAccuracy')
          ? TrackingAccuracy.parse(
              map['stationaryDesiredAccuracy'],
              fallback: map.containsKey('desiredAccuracy')
                  ? TrackingAccuracy.parse(
                      map['desiredAccuracy'],
                      fallback: accuracy,
                    )
                  : accuracy,
            )
          : null,
      movingDistanceFilterMeters: integer('movingDistanceFilterMeters'),
      movingInterval: duration('movingIntervalMs'),
      stationaryDistanceFilterMeters: integer('stationaryDistanceFilterMeters'),
      stationaryInterval: duration('stationaryIntervalMs'),
      maximumAcceptedAccuracyMeters: decimal('maximumAcceptedAccuracyMeters'),
      maximumPlausibleSpeedMetersPerSecond:
          decimal('maximumPlausibleSpeedMetersPerSecond') ?? 70,
      stationaryConfirmationDuration: Duration(
        milliseconds: integer('stationaryConfirmationMs') ?? 90000,
      ),
      minimumStopDuration: Duration(
        milliseconds: integer('minimumStopDurationMs') ?? 300000,
      ),
      stationaryProbeDisplacementMeters:
          decimal('stationaryProbeDisplacementMeters') ?? 30,
      turnCaptureDegrees: decimal('turnCaptureDegrees'),
      stationaryConfidenceThreshold:
          integer('stationaryConfidenceThreshold') ?? 75,
      movingConfidenceThreshold: integer('movingConfidenceThreshold') ?? 60,
      movingConfirmationCount: integer('movingConfirmationCount') ?? 1,
      activityRecognitionInterval: Duration(
        milliseconds: integer('activityRecognitionIntervalMs') ?? 5000,
      ),
      captureIntent: RouteCaptureIntent.values.firstWhere(
        (value) => value.name == map['captureIntent'],
        orElse: () => RouteCaptureIntent.adaptive,
      ),
      activityFreshnessThreshold: Duration(
        milliseconds: integer('activityFreshnessThresholdMs') ?? 30000,
      ),
      staleActivityFallback: StaleActivityFallback.values.firstWhere(
        (value) => value.name == map['staleActivityFallback'],
        orElse: () => StaleActivityFallback.keepMovingProfile,
      ),
      motionFusionMode: MotionFusionMode.values.firstWhere(
        (value) => value.name == map['motionFusionMode'],
        orElse: () => MotionFusionMode.platformActivityOnly,
      ),
      unknownMotionFallback: UnknownMotionFallback.values.firstWhere(
        (value) => value.name == map['unknownMotionFallback'],
        orElse: () => UnknownMotionFallback.keepMovingProfile,
      ),
      motionEvidenceFreshness: Duration(
        milliseconds: integer('motionEvidenceFreshnessMs') ?? 30000,
      ),
      sensorProbeDuration: Duration(
        milliseconds: integer('sensorProbeDurationMs') ?? 4000,
      ),
      sensorProbeCooldown: Duration(
        milliseconds: integer('sensorProbeCooldownMs') ?? 20000,
      ),
      sensorProbeMaximumDurationPerHour: Duration(
        milliseconds: integer('sensorProbeMaximumDurationPerHourMs') ?? 180000,
      ),
      mockLocationPolicy: MockLocationPolicy.values.firstWhere(
        (value) => value.name == map['mockLocationPolicy'],
        orElse: () => map['rejectMockLocations'] == true
            ? MockLocationPolicy.reject
            : MockLocationPolicy.flag,
      ),
      batchPointCount: integer('batchPointCount') ?? 25,
      batchMaxAge: Duration(milliseconds: integer('batchMaxAgeMs') ?? 120000),
      largeGapThreshold: map.containsKey('largeGapThresholdMs')
          ? Duration(milliseconds: integer('largeGapThresholdMs')!)
          : null,
      maximumProviderFixAge: duration('maximumProviderFixAgeMs'),
      callbackHealthWarningThreshold:
          duration('callbackHealthWarningThresholdMs') ??
              const Duration(minutes: 2),
      acceptedGeometryGapThreshold: duration('acceptedGeometryGapThresholdMs'),
      continuityPolicy: TrackingContinuityPolicy.parse(
        map['continuityPolicy'],
      ),
      // A missing key resolves like the constructor, so a partial map and
      // `TrackingConfig(...)` with the same fields are identical.
      firstFixTimeout: duration('firstFixTimeoutMs'),
      androidNotificationTitle:
          map['notificationTitle'] as String? ?? 'Location tracking active',
      androidNotificationText:
          map['notificationText'] as String? ?? 'Recording your route',
      androidNotificationPauseLabel: map['notificationPauseLabel'] as String?,
      androidNotificationStopLabel: map['notificationStopLabel'] as String?,
      iosTerminationRecoveryMode: IosTerminationRecoveryMode.values.firstWhere(
        (mode) => mode.name == map['iosTerminationRecoveryMode'],
        orElse: () => IosTerminationRecoveryMode.significantChange,
      ),
      // Like every other key, a missing version resolves like the
      // constructor. Configurations the package persisted before the key
      // existed are marked legacy where they are decoded from storage.
      motionPolicyVersion: TrackingPolicyVersions.resolveMotionPolicy(
        integer('motionPolicyVersion') ?? TrackingPolicyVersions.motionPolicy,
      ),
      samplingPolicyVersion: TrackingPolicyVersions.resolveSamplingPolicy(
        integer('samplingPolicyVersion') ??
            TrackingPolicyVersions.samplingPolicy,
      ),
    );
  }

  factory TrackingConfig.fromJson(String source) => TrackingConfig.fromMap(
        (jsonDecode(source) as Map).cast<String, Object?>(),
      );
}

/// Package-level storage and export configuration.
final class TrackingConfiguration {
  const TrackingConfiguration({
    this.databaseName = 'flutter_background_location.sqlite',
    this.exportDirectoryName = 'flutter_background_location',
    this.recordRetentionPolicy = TrackRecordRetentionPolicy.keepAll,
    this.defaultTrackingConfig = const TrackingConfig(),
    this.maximumUploadBatchPointCount = 100,
    this.maximumUploadBatchBytes = 256 * 1024,
    this.uploadLeaseDuration = const Duration(minutes: 2),
    this.uploadInitialBackoff = const Duration(seconds: 5),
    this.uploadMaximumBackoff = const Duration(minutes: 15),
    this.uploadRecoveryInterval = const Duration(seconds: 30),
    this.recordingDetail = RouteRecordingDetail.automatic,
    this.includeRoutesInBackup = false,
    this.storageWarningBytes,
  })  : assert(maximumUploadBatchPointCount > 0),
        assert(maximumUploadBatchBytes > 0),
        assert(storageWarningBytes == null || storageWarningBytes > 0);

  final String databaseName;
  final String exportDirectoryName;
  final TrackRecordRetentionPolicy recordRetentionPolicy;
  final TrackingConfig defaultTrackingConfig;
  final int maximumUploadBatchPointCount;
  final int maximumUploadBatchBytes;
  final Duration uploadLeaseDuration;
  final Duration uploadInitialBackoff;
  final Duration uploadMaximumBackoff;

  /// First delay of the upload recovery check. While leftover uploads exist
  /// the delay doubles toward 15 minutes; an empty outbox stops the check
  /// until an upload fails again.
  final Duration uploadRecoveryInterval;

  /// Detail recorded beside the clean route; see [RouteRecordingDetail].
  ///
  /// The default, [RouteRecordingDetail.automatic], records everything in
  /// debug builds and only the clean route, its stops and its segment
  /// boundaries in profile and release builds. Diagnostics (health events,
  /// native step-counter diagnostics, raw native error text, diagnostic
  /// export properties) follow the same mode. Set
  /// [RouteRecordingDetail.full] or [RouteRecordingDetail.clean] only to
  /// force one, such as for a release field test; capture, accepted points,
  /// distance, stops, steps and uploads are the same in every mode.
  final RouteRecordingDetail recordingDetail;

  /// Whether the phone's own backup includes the recorded routes.
  ///
  /// Off by default, because routes show where somebody has been: they stay
  /// on this phone, out of Google's backup and transfer to a new phone, and
  /// out of iCloud and computer backups. A lost or replaced phone then loses
  /// the routes that were not uploaded or exported.
  ///
  /// On Android the backup of the whole app is limited to 25 MB, which a few
  /// weeks of routes can exceed; it then stops for all of the app's data.
  ///
  /// The choice can change between app versions. Android then moves the
  /// database once when it opens. A repository passed to
  /// `TrackingClient.open` is not affected.
  final bool includeRoutesInBackup;

  /// Size of the route database from which the health report says
  /// `route_storage_large`; null, the default, for never.
  ///
  /// The package never deletes routes by itself. Offer it to the user with
  /// `tracking.storage.deleteRoutesBefore`. An hour on the move takes about
  /// half a megabyte in a release build.
  final int? storageWarningBytes;

  TrackingConfiguration copyWith({
    String? databaseName,
    String? exportDirectoryName,
    TrackRecordRetentionPolicy? recordRetentionPolicy,
    TrackingConfig? defaultTrackingConfig,
    int? maximumUploadBatchPointCount,
    int? maximumUploadBatchBytes,
    Duration? uploadLeaseDuration,
    Duration? uploadInitialBackoff,
    Duration? uploadMaximumBackoff,
    Duration? uploadRecoveryInterval,
    RouteRecordingDetail? recordingDetail,
    bool? includeRoutesInBackup,
    int? storageWarningBytes,
  }) =>
      TrackingConfiguration(
        databaseName: databaseName ?? this.databaseName,
        exportDirectoryName: exportDirectoryName ?? this.exportDirectoryName,
        recordRetentionPolicy:
            recordRetentionPolicy ?? this.recordRetentionPolicy,
        defaultTrackingConfig:
            defaultTrackingConfig ?? this.defaultTrackingConfig,
        maximumUploadBatchPointCount:
            maximumUploadBatchPointCount ?? this.maximumUploadBatchPointCount,
        maximumUploadBatchBytes:
            maximumUploadBatchBytes ?? this.maximumUploadBatchBytes,
        uploadLeaseDuration: uploadLeaseDuration ?? this.uploadLeaseDuration,
        uploadInitialBackoff: uploadInitialBackoff ?? this.uploadInitialBackoff,
        uploadMaximumBackoff: uploadMaximumBackoff ?? this.uploadMaximumBackoff,
        uploadRecoveryInterval:
            uploadRecoveryInterval ?? this.uploadRecoveryInterval,
        recordingDetail: recordingDetail ?? this.recordingDetail,
        includeRoutesInBackup:
            includeRoutesInBackup ?? this.includeRoutesInBackup,
        storageWarningBytes: storageWarningBytes ?? this.storageWarningBytes,
      );

  void validate({String context = 'TrackingConfiguration'}) {
    final errors = <String>[];
    if (databaseName.trim().isEmpty) {
      errors.add('databaseName must not be empty');
    }
    if (exportDirectoryName.trim().isEmpty) {
      errors.add('exportDirectoryName must not be empty');
    }
    if (maximumUploadBatchPointCount <= 0) {
      errors.add('maximumUploadBatchPointCount must be greater than zero');
    }
    if (maximumUploadBatchBytes <= 0) {
      errors.add('maximumUploadBatchBytes must be greater than zero');
    }
    if ((storageWarningBytes ?? 1) <= 0) {
      errors.add('storageWarningBytes must be greater than zero');
    }
    _positiveDuration(errors, 'uploadLeaseDuration', uploadLeaseDuration);
    _positiveDuration(errors, 'uploadInitialBackoff', uploadInitialBackoff);
    _positiveDuration(errors, 'uploadMaximumBackoff', uploadMaximumBackoff);
    _positiveDuration(errors, 'uploadRecoveryInterval', uploadRecoveryInterval);
    try {
      defaultTrackingConfig.validate(context: '$context.defaultTrackingConfig');
    } on TrackingConfigurationException catch (error) {
      errors.add(error.message);
    }
    if (errors.isEmpty) return;
    throw TrackingConfigurationException(
      code: 'invalid_configuration',
      message: '$context is invalid: ${errors.join('; ')}.',
    );
  }
}

void _positiveDuration(List<String> errors, String name, Duration value) {
  if (value <= Duration.zero) {
    errors.add('$name must be greater than zero');
  }
}

void _positiveFiniteDouble(List<String> errors, String name, double value) {
  if (!value.isFinite || value <= 0) {
    errors.add('$name must be finite and greater than zero');
  }
}

void _percent(List<String> errors, String name, int value) {
  if (value < 0 || value > 100) {
    errors.add('$name must be between 0 and 100');
  }
}
