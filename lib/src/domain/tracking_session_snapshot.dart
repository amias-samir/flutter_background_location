import 'activity_snapshot.dart';
import 'motion_evidence.dart';
import 'track.dart';
import 'track_point.dart';
import 'tracker_status.dart';
import 'tracking_health.dart';
import 'tracking_readiness.dart';

/// The multi-day Trip a session is about: the one the open day belongs to,
/// or, while no route is open, the newest one waiting for its next day.
final class CurrentTrip {
  const CurrentTrip({
    required this.id,
    required this.startedAt,
    required this.dayNumber,
    required this.isBetweenDays,
    this.routeId,
  });

  /// What `continueTrip`, `completeTrip` and `exportTrip` take.
  final String id;

  /// The Trip's name with its start time, like `Trip.routeId`.
  final String? routeId;

  final DateTime startedAt;

  /// The open day, counted from 1; between two days, the one that ended last.
  final int dayNumber;

  /// Whether the last day has ended and the next has not started.
  final bool isBetweenDays;
}

/// Lifecycle commands currently safe for the host UI to show.
final class TrackingLifecycleActions {
  const TrackingLifecycleActions({
    required this.canStartNew,
    required this.canPause,
    required this.canResume,
    required this.canComplete,
    required this.commandInProgress,
    this.needsSetup = false,
    this.canEndDay = false,
    this.canContinueTrip = false,
    this.canCompleteTrip = false,
  });

  final bool canStartNew;
  final bool canPause;
  final bool canResume;
  final bool canComplete;
  final bool commandInProgress;

  /// Whether a missing permission or setting, and nothing else, stops the user
  /// from starting or resuming: offer `prepareToRecord` instead of a disabled
  /// Start button.
  final bool needsSetup;

  /// Whether `endCurrentDay` ends the open day of a Trip. False for a route
  /// started on its own: offer [canComplete] there.
  final bool canEndDay;

  /// Whether `continueTrip` starts the next day of
  /// [TrackingSessionSnapshot.currentTrip].
  final bool canContinueTrip;

  /// Whether `completeTrip` finishes [TrackingSessionSnapshot.currentTrip],
  /// together with its open day or between two days.
  final bool canCompleteTrip;

  /// The commands [status] and [currentTrack] allow, and those for
  /// [currentTrip] where the app records Trips.
  factory TrackingLifecycleActions.fromState({
    required TrackerStatus status,
    required Track? currentTrack,
    required TrackingReadiness readiness,
    CurrentTrip? currentTrip,
  }) {
    final trackStatus = currentTrack?.status;
    // The phone does not record the route, although the database could not
    // store that yet. No command is running, and it can be resumed.
    final ended = (status.lifecycle == TrackerLifecycle.interrupted ||
            status.lifecycle == TrackerLifecycle.failed) &&
        (trackStatus == TrackStatus.starting ||
            trackStatus == TrackStatus.active ||
            trackStatus == TrackStatus.stopping);
    final commandInProgress = status.lifecycle == TrackerLifecycle.starting ||
        status.lifecycle == TrackerLifecycle.stopping ||
        !ended &&
            (trackStatus == TrackStatus.starting ||
                trackStatus == TrackStatus.stopping);
    final resumable = ended ||
        trackStatus == TrackStatus.paused ||
        trackStatus == TrackStatus.interrupted;
    final active = trackStatus == TrackStatus.active;
    final startable = currentTrack == null ||
        trackStatus == TrackStatus.completed ||
        trackStatus == TrackStatus.failed;
    final canStartNew = !commandInProgress && readiness.canStart && startable;
    final canComplete = !commandInProgress && (active || resumable);
    final betweenDays = currentTrip?.isBetweenDays ?? false;
    return TrackingLifecycleActions(
      canStartNew: canStartNew,
      canPause: !commandInProgress &&
          active &&
          status.lifecycle == TrackerLifecycle.tracking,
      canResume: !commandInProgress && resumable && readiness.canStart,
      canComplete: canComplete,
      commandInProgress: commandInProgress,
      needsSetup:
          !commandInProgress && !readiness.canStart && (startable || resumable),
      canEndDay: canComplete && currentTrip != null && !betweenDays,
      canContinueTrip: canStartNew && betweenDays,
      canCompleteTrip: betweenDays
          ? !commandInProgress && startable
          : canComplete && currentTrip != null,
    );
  }
}

/// Replaying, coordinate-safe current tracking session snapshot.
final class TrackingSessionSnapshot {
  const TrackingSessionSnapshot({
    required this.revision,
    required this.observedAt,
    required this.status,
    required this.currentTrack,
    required this.activity,
    required this.lastPoint,
    required this.readiness,
    required this.allowedActions,
    this.health,
    this.fixState = TrackingFixState.idle,
    this.blockerCode,
    this.blockerRecoveryToken,
    this.unsavedFixCount = 0,
    this.lastAcceptedAt,
    this.currentTrip,
  });

  final int revision;
  final DateTime observedAt;
  final TrackerStatus status;
  final Track? currentTrack;

  /// The multi-day Trip [currentTrack] is a day of, or the newest one waiting
  /// for its next day while no route is open. Null for a route started on its
  /// own, and when no Trip is open.
  final CurrentTrip? currentTrip;
  final ActivitySnapshot activity;

  /// The newest fix of [currentTrack], also one the route left out because it
  /// was too inaccurate ([TrackPoint.accepted] is false).
  final TrackPoint? lastPoint;

  /// When the newest fix that became part of [currentTrack] was recorded, or
  /// null before the first one.
  ///
  /// While the phone moves, an old value next to a new [lastPoint] means weak
  /// GPS. At a stop it stays old: the route does not grow there.
  final DateTime? lastAcceptedAt;
  final TrackingReadiness readiness;
  final TrackingLifecycleActions allowedActions;
  final TrackingHealthSnapshot? health;
  final TrackingFixState fixState;

  /// Latest fused motion evidence reported by native capture.
  MotionEvidenceSnapshot? get motionEvidence => status.motionEvidence;

  /// Whether the phone is recording the current route right now. False while
  /// it waits for [captureBlocker] to go away, although the route is active.
  ///
  /// True under [CaptureBlocker.batterySaverStopsLocation]: Android delivers
  /// no fixes while the screen is off then, and does again once it is on.
  bool get isRecordingNow =>
      status.lifecycle == TrackerLifecycle.tracking &&
      (captureBlocker == null ||
          captureBlocker == CaptureBlocker.batterySaverStopsLocation);

  /// Why the phone cannot record right now, or null when it can: one of
  /// [CaptureBlocker]'s codes. The recording continues by itself once the
  /// cause is gone.
  String? get captureBlocker => status.captureBlocker;

  /// Fixes the phone recorded while the app was closed that are still being
  /// stored, oldest first. The numbers of the route rise until this is 0;
  /// lifecycle commands wait for it.
  final int unsavedFixCount;

  /// Redacted reason that current-session actions are unavailable.
  final String? blockerCode;

  /// Ephemeral opaque token required to resolve [blockerCode].
  ///
  /// It contains no route or owner metadata and becomes stale when the
  /// underlying conflict changes.
  final String? blockerRecoveryToken;
}

/// Computes route-list actions for a selected stored route.
final class TrackAvailableActions {
  const TrackAvailableActions({
    required this.canView,
    required this.canExport,
    required this.canDelete,
  });

  final bool canView;
  final bool canExport;
  final bool canDelete;
}

TrackAvailableActions availableActionsFor(Track track) {
  final terminal = track.status == TrackStatus.completed ||
      track.status == TrackStatus.failed;
  return TrackAvailableActions(
    canView: track.acceptedPointCount > 0 || track.rejectedPointCount > 0,
    canExport: track.status == TrackStatus.completed,
    canDelete: terminal,
  );
}
