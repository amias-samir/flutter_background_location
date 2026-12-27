import 'dart:async';

import '../domain/permission_state.dart';
import '../domain/tracker_status.dart';
import '../domain/tracking_readiness.dart';
import '../domain/tracking_settings.dart';
import 'tracking_client.dart';

/// Takes the user from a fresh install to a phone that can record.
///
/// Works with every [TrackingController], including the package's fakes.
extension TrackingSetup on TrackingController {
  /// Asks for every permission recording needs, one system dialog at a time
  /// and in the order the platforms require, and returns where it ended.
  ///
  /// Call it from a button while [TrackingLifecycleActions.needsSetup] is
  /// true:
  ///
  /// ```dart
  /// final readiness = await tracking.prepareToRecord(
  ///   explainBackground: () => showBackgroundLocationDialog(context),
  /// );
  /// if (readiness.canStart) {
  ///   await tracking.startNewTrack(request);
  /// } else if (readiness.needsSettings) {
  ///   // Say why, then:
  ///   await tracking.openSetupSettings();
  /// }
  /// ```
  ///
  /// [explainBackground] shows the app's own explanation of why it records the
  /// location, also in the background, and returns whether the user agrees.
  /// It comes once, before the first question about the location, as Google
  /// Play requires; without agreement nothing is asked. For an iPhone, Apple
  /// asks for a single button that goes on, so return true there.
  ///
  /// The activity permission improves stops and counts steps but is not needed
  /// to record; it is asked last, unless [askForActivity] is false, and a
  /// refusal changes nothing.
  ///
  /// Each question is asked at most once per call; precise location is one of
  /// its own, for a user who chose the approximate one first. After a refusal
  /// the returned readiness is not [TrackingReadiness.canStart], and its
  /// [TrackingReadiness.nextAction] names what is missing. On iPhone,
  /// notifications only tell that a recording has stopped: a refusal there
  /// blocks nothing.
  Future<TrackingReadiness> prepareToRecord({
    required FutureOr<bool> Function() explainBackground,
    bool askForActivity = true,
  }) async {
    final asked = <String>{};
    bool? agreed;
    Future<bool> explain() async => agreed ??= await explainBackground();
    var readiness = await checkReadiness();
    while (true) {
      final action = readiness.nextAction;
      final question = readiness.issues
              .where((issue) => issue.action == action)
              .firstOrNull
              ?.code ??
          action.name;
      if (action == TrackingReadinessAction.requestActivityRecognition &&
          !askForActivity) {
        return readiness;
      }
      switch (action) {
        case TrackingReadinessAction.explainBackgroundLocation:
          if (!asked.add(question) || !await explain()) return readiness;
          // The explanation may have sent the user to settings.
          readiness = await checkReadiness();
          for (final issue in readiness.issues) {
            if (issue.action == action) {
              readiness = await acknowledgeReadinessEducation(issue.code);
              break;
            }
          }
        case TrackingReadinessAction.requestForegroundLocation ||
              TrackingReadinessAction.requestBackgroundLocation ||
              TrackingReadinessAction.requestNotification ||
              TrackingReadinessAction.requestActivityRecognition:
          if (agreed == null &&
              action == TrackingReadinessAction.requestForegroundLocation &&
              readiness.permissions.location !=
                  LocationPermissionLevel.always) {
            if (!await explain()) return readiness;
            // The explanation may have sent the user to settings.
            readiness = await checkReadiness();
            continue;
          }
          // Still missing after it was asked: the user refused.
          if (!asked.add(question)) return readiness;
          readiness = await requestNextPermission();
        case TrackingReadinessAction.none ||
              TrackingReadinessAction.openAppSettings ||
              TrackingReadinessAction.enableLocationServices ||
              TrackingReadinessAction.enablePreciseLocation ||
              TrackingReadinessAction.unsupported ||
              TrackingReadinessAction.unknown:
          return readiness;
      }
    }
  }

  /// Opens the settings page that fixes what the current session is missing,
  /// or what the recording waits for
  /// ([TrackingSessionSnapshot.captureBlocker]): the phone's location switch,
  /// or this app's permissions and battery use.
  ///
  /// The session refreshes by itself when the user comes back, and a waiting
  /// recording goes on by itself.
  Future<TrackingSettingsResult> openSetupSettings() {
    final session = currentSession;
    final locationIsOff = session.captureBlocker == null
        ? session.readiness.nextAction ==
            TrackingReadinessAction.enableLocationServices
        : session.captureBlocker == CaptureBlocker.locationServicesDisabled;
    return openSettings(
      locationIsOff
          ? TrackingSettingsDestination.locationServices
          : TrackingSettingsDestination.application,
    );
  }
}
