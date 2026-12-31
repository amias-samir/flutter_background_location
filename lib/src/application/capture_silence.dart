import '../domain/activity_snapshot.dart';
import '../domain/tracker_status.dart';
import '../domain/tracking_config.dart';

/// How long a recording may go without a fix before that means something is
/// wrong, or null when silence is normal.
///
/// - At a stop the phone reports a fix only after it has moved, so a still
///   phone is silent for hours.
/// - While moving, High and Precised record one fix per interval whatever the
///   distance, so a few minutes without one is a GPS that gives nothing.
/// - Other settings report a fix only after a distance. Without activity
///   readings that say the phone moves, it may just as well lie still.
Duration? captureSilenceLimit({
  required TrackingConfig config,
  required SamplingProfile profile,
  required ActivitySnapshot activity,
}) {
  if (profile == SamplingProfile.stationary) return null;
  final everyInterval = config.movingDistanceFilterMeters <= 0 ||
      config.samplingPolicyVersion >= 2 &&
          (config.accuracy == TrackingAccuracy.high ||
              config.accuracy == TrackingAccuracy.precised);
  if (!everyInterval && !_saysMoving(activity, config)) return _unsureLimit;
  final patient = config.movingInterval * 4;
  return patient > _movingLimit ? patient : _movingLimit;
}

const _movingLimit = Duration(minutes: 3);
const _unsureLimit = Duration(minutes: 60);

bool _saysMoving(ActivitySnapshot activity, TrackingConfig config) =>
    activity.type.indicatesMovement &&
    activity.evidenceState == ActivityEvidenceState.fresh &&
    activity.confidence >= config.movingConfidenceThreshold;
