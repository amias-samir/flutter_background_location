import '../domain/fix_quality.dart';
import '../domain/location_sample.dart';
import '../domain/track_point.dart';
import '../domain/tracker_status.dart';
import '../domain/tracking_config.dart';
import '../domain/tracking_configuration_epoch.dart';
import '../domain/tracking_continuity.dart';

/// Detects and classifies the accepted-geometry gap a fix ends, if any.
///
/// Pure, so the live client and a review of a recorded route decide gaps the
/// same way.
abstract final class ContinuityGapDetector {
  /// The gap decision for [sample], an accepted fix of [trackId]'s segment
  /// [currentSegmentId], or null when it ends no gap worth deciding.
  ///
  /// [fallbackLifecycle] and [fallbackSamplingProfile] stand in for a sample
  /// that carries neither. [clockMovedBack] tells that the device's clock was
  /// set back since the last fix, so times on either side can't be compared.
  /// [impossibleJump] tells that nothing travels from the last accepted fix to
  /// this one in the time between them. [captureBlockedBy] tells why the phone
  /// had withheld location, when a rejected fix since the last accepted one
  /// brought it ([LocationSample.captureBlockedBy]); [sample]'s own is always
  /// read. [heldAtPlace] is the newest fix since [previousAccepted] that was at
  /// the place of a stay (`DecisionStep.heldAtPlace`).
  static TrackingContinuityDecision? detect({
    required TrackingConfig config,
    required String trackId,
    required LocationSample sample,
    required FixQualityDecision quality,
    required TrackPoint? previousAccepted,
    required TrackPoint? previousRaw,
    required String currentSegmentId,
    required int continuityPolicyVersion,
    required TrackingConfigurationEpoch? policyEpoch,
    required TrackerLifecycle fallbackLifecycle,
    required SamplingProfile fallbackSamplingProfile,
    bool? stayExplainsGap,
    bool clockMovedBack = false,
    bool impossibleJump = false,
    String? captureBlockedBy,
    TrackPoint? heldAtPlace,
  }) {
    if (previousAccepted == null) return null;
    // Rejected callbacks are already retained as point-quality evidence. A
    // continuity gap describes the edge to the next accepted anchor, not each
    // rejected callback itself; recording both inflated gap counts and map
    // markers without adding route information.
    if (!quality.acceptedForGeometry) return null;

    final acceptedGap = sample.capturedAt.difference(
      previousAccepted.capturedAt,
    );
    final rawReceiptGap = previousRaw?.nativeReceivedAt == null ||
            sample.nativeReceivedAt == null
        ? null
        : sample.nativeReceivedAt!.difference(previousRaw!.nativeReceivedAt!);
    // Continuity policy 4 or later: whether the capture restarted since the
    // last fix that tells where the route was: its last point, or a fix at the
    // stay that followed it, which shows the phone stayed there, restart or
    // not. The first fixes after a restart are often too poor to keep, or far
    // from the place of a stay, and compared with one of those the restart is
    // invisible: the route then ran straight across it.
    final fourOrLater = TrackingPolicyVersions.resolveContinuityPolicy(
          continuityPolicyVersion,
        ) >=
        4;
    final captureReference = fourOrLater && stayExplainsGap != null
        ? heldAtPlace ?? previousAccepted
        : previousRaw;
    final generationChanged = captureReference?.captureGenerationId != null &&
        sample.captureGenerationId != null &&
        captureReference!.captureGenerationId != sample.captureGenerationId;
    final monotonicDomainChanged =
        captureReference?.monotonicDomainId != null &&
            sample.monotonicDomainId != null &&
            captureReference!.monotonicDomainId != sample.monotonicDomainId;
    // The phone withheld location since the last route point. Switched off or
    // not permitted, that ended the capture. Battery Saver leaves it running,
    // and single fixes still arrive: there only a silence is a gap, and a stay
    // whose fixes were held on both sides of it explains it.
    final lostLocation =
        (captureBlockedBy ?? sample.captureBlockedBy) != null &&
            (generationChanged ||
                monotonicDomainChanged ||
                stayExplainsGap != true &&
                    acceptedGap >= TrackingContinuityGap.visibleProviderGap);
    final alreadyAcrossLifecycleBoundary =
        previousAccepted.segmentId != currentSegmentId;
    final hasInterveningRejectedFixes = previousRaw != null &&
        previousRaw.sequence > previousAccepted.sequence &&
        !previousRaw.accepted;
    final acceptedGapDiagnostic =
        acceptedGap > config.acceptedGeometryGapThreshold;
    final rawGapDiagnostic = rawReceiptGap != null &&
        rawReceiptGap > config.callbackHealthWarningThreshold;
    // Continuity policy 4 also decides every accepted gap that could be
    // visible, so a silent phone and one with rejected fixes are judged alike.
    final visibleLengthGap =
        fourOrLater && acceptedGap >= TrackingContinuityGap.visibleProviderGap;

    if (!acceptedGapDiagnostic &&
        !rawGapDiagnostic &&
        !visibleLengthGap &&
        !quality.issues.contains(FixQualityIssue.largeGap) &&
        !generationChanged &&
        !monotonicDomainChanged &&
        !alreadyAcrossLifecycleBoundary &&
        !hasInterveningRejectedFixes &&
        !lostLocation &&
        !clockMovedBack &&
        !impossibleJump) {
      return null;
    }

    final lifecycle = sample.nativeLifecycle ?? fallbackLifecycle;
    final sampling = sample.samplingProfile ?? fallbackSamplingProfile;
    final callbackHealthy = rawReceiptGap == null ||
        rawReceiptGap <= config.callbackHealthWarningThreshold;
    final batchingObserved = acceptedGapDiagnostic && callbackHealthy;
    final previousEpochId = previousAccepted.configurationEpochId;
    final runtimeConfigurationBoundary = policyEpoch != null &&
        policyEpoch.epochNumber > 1 &&
        previousEpochId != null &&
        previousEpochId != policyEpoch.id &&
        !acceptedGapDiagnostic;
    final decision = TrackingContinuityClassifier(
      policy: config.continuityPolicy,
      policyVersion: continuityPolicyVersion,
    ).classify(
      TrackingContinuityEvidence(
        currentAcceptedForGeometry: quality.acceptedForGeometry,
        expectedTrackId: trackId,
        currentTrackId: sample.trackId ?? trackId,
        previousCaptureGenerationId: captureReference?.captureGenerationId,
        currentCaptureGenerationId: sample.captureGenerationId,
        previousMonotonicDomainId: captureReference?.monotonicDomainId,
        currentMonotonicDomainId: sample.monotonicDomainId,
        nativeLifecycle: lifecycle,
        samplingProfile: sampling,
        serviceHealthy: lifecycle == TrackerLifecycle.tracking ||
            lifecycle == TrackerLifecycle.starting,
        permissionAndServiceAvailable:
            lifecycle != TrackerLifecycle.failed && !lostLocation,
        hasInterveningRejectedFixes: hasInterveningRejectedFixes,
        providerBatchingObserved: batchingObserved,
        providerAvailable:
            sample.provider != null && sample.provider!.trim().isNotEmpty,
        explicitBoundaryCause: alreadyAcrossLifecycleBoundary
            ? TrackingGapCause.explicitPause
            : clockMovedBack
                ? TrackingGapCause.nativeInterruption
                : null,
        acceptedGeometryGap: acceptedGap,
        rawReceiptGap: rawReceiptGap,
        runtimeConfigurationBoundary: runtimeConfigurationBoundary,
        interveningFixesHeldAtStop: hasInterveningRejectedFixes &&
            (_isStopHoldReason(previousRaw.rejectionReason) ||
                previousRaw.qualityFlags & TrackPointQualityFlag.duringStop !=
                    0),
        stayExplainsGap: stayExplainsGap,
      ),
    );
    if (!impossibleJump ||
        decision.treatment == TrackingGapTreatment.startNewSegment) {
      return decision;
    }
    return TrackingContinuityDecision(
      cause: TrackingGapCause.unknown,
      treatment: TrackingGapTreatment.startNewSegment,
      excludeConnectorFromMeasuredDistance: true,
      policyVersion: decision.policyVersion,
    );
  }

  static bool _isStopHoldReason(String? reason) =>
      reason == FixQualityIssue.stationaryHold ||
      reason == FixQualityIssue.stationaryOutlier;
}
