import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/continuity_gap_detector.dart';
import 'package:flutter_test/flutter_test.dart';

// ACC-2: a capture restart splits the route at the next accepted fix, however
// many rejected fixes the new capture delivered first.

final _t0 = DateTime.utc(2026, 11, 5, 3);

LocationSample _sample(
  int seconds, {
  String generation = 'generation-2',
  String domain = 'boot-1',
}) =>
    LocationSample(
      latitude: 0.5,
      longitude: 0.5 + seconds * 0.00001,
      capturedAt: _t0.add(Duration(seconds: seconds)),
      nativeReceivedAt: _t0.add(Duration(seconds: seconds)),
      horizontalAccuracy: 5,
      provider: 'fused',
      trackId: 'track',
      nativeLifecycle: TrackerLifecycle.tracking,
      captureGenerationId: generation,
      monotonicDomainId: domain,
    );

TrackPoint _point(
  int sequence,
  int seconds, {
  required bool accepted,
  String generation = 'generation-1',
  String domain = 'boot-1',
  String? rejectionReason,
}) =>
    TrackPoint(
      id: 'point-$sequence',
      trackId: 'track',
      segmentId: 'segment',
      sequence: sequence,
      latitude: 0.5,
      longitude: 0.5 + seconds * 0.00001,
      capturedAt: _t0.add(Duration(seconds: seconds)),
      persistedAt: _t0.add(Duration(seconds: seconds)),
      nativeReceivedAt: _t0.add(Duration(seconds: seconds)),
      horizontalAccuracy: 5,
      accepted: accepted,
      rejectionReason: rejectionReason,
      qualityFlags: TrackPointQualityFlag.none,
      activityType: TrackingActivityType.unknown,
      activityConfidence: 0,
      motionState: MotionState.unknown,
      isMocked: false,
      mockDetectionAvailable: true,
      captureGenerationId: generation,
      monotonicDomainId: domain,
    );

TrackingContinuityDecision? _detect(
  LocationSample sample, {
  required TrackPoint accepted,
  required TrackPoint raw,
  int policy = 4,
  bool? stay = false,
  TrackPoint? atPlace,
}) =>
    ContinuityGapDetector.detect(
      config: const TrackingConfig(),
      trackId: 'track',
      sample: sample,
      quality: FixQualityDecision(
        acceptedForGeometry: true,
        acceptedForMotionEvidence: true,
        issues: const <String>[],
        policyVersion: 5,
        qualityFlags: TrackPointQualityFlag.none,
      ),
      previousAccepted: accepted,
      previousRaw: raw,
      currentSegmentId: 'segment',
      continuityPolicyVersion: policy,
      policyEpoch: null,
      fallbackLifecycle: TrackerLifecycle.tracking,
      fallbackSamplingProfile: SamplingProfile.moving,
      stayExplainsGap: stay,
      heldAtPlace: atPlace,
    );

void main() {
  final before = _point(1, 0, accepted: true);

  test('a rejected first fix does not hide a capture restart', () {
    final decision = _detect(
      _sample(190),
      accepted: before,
      raw: _point(2, 180,
          accepted: false,
          generation: 'generation-2',
          rejectionReason: 'poor_accuracy'),
    );
    expect(decision!.treatment, TrackingGapTreatment.startNewSegment);
    expect(decision.cause, TrackingGapCause.nativeInterruption);
    expect(decision.excludeConnectorFromMeasuredDistance, isTrue);
  });

  test('nor a reboot', () {
    final decision = _detect(
      _sample(190, domain: 'boot-2'),
      accepted: before,
      raw: _point(2, 180,
          accepted: false,
          generation: 'generation-2',
          domain: 'boot-2',
          rejectionReason: 'poor_accuracy'),
    );
    expect(decision!.treatment, TrackingGapTreatment.startNewSegment);
    expect(decision.cause, TrackingGapCause.processRestart);
  });

  test('a restart during a stay at one place keeps the segment decisions', () {
    // Held fixes of the new capture came before this one, at the same place:
    // the stay, not a straight line, explains the gap.
    final held = _point(2, 180,
        accepted: false,
        generation: 'generation-2',
        rejectionReason: 'stationary_hold');
    final decision = _detect(
      _sample(190),
      accepted: before,
      raw: held,
      stay: true,
      atPlace: held,
    );
    expect(decision!.treatment, TrackingGapTreatment.retainCurrentSegment);
    expect(decision.cause, TrackingGapCause.expectedStationarySuppression);
  });

  test('a stay the new capture never saw does not hide the restart', () {
    // The phone was already on its way when the new capture began, and its
    // first fixes were held back as errors at the place it had left.
    final decision = _detect(
      _sample(190),
      accepted: before,
      raw: _point(3, 180,
          accepted: false,
          generation: 'generation-2',
          rejectionReason: 'stationary_outlier'),
      stay: true,
      atPlace:
          _point(2, 60, accepted: false, rejectionReason: 'stationary_hold'),
    );
    expect(decision!.treatment, TrackingGapTreatment.startNewSegment);
    expect(decision.cause, TrackingGapCause.nativeInterruption);
  });

  test('older continuity policies decide as they recorded', () {
    final decision = _detect(
      _sample(190),
      accepted: before,
      raw: _point(2, 180,
          accepted: false,
          generation: 'generation-2',
          rejectionReason: 'poor_accuracy'),
      policy: 3,
      stay: null,
    );
    expect(decision!.treatment, TrackingGapTreatment.retainCurrentSegment);
  });
}
