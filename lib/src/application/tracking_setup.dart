import 'dart:async';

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
  /// [explainBackground] shows the app's own explanation of why it needs the
  /// location in the background and returns whether the user agrees. Both app
  /// stores require it before the background permission is requested, so
  /// without agreement the call ends there.
  ///
  /// The activity permission improves stops and counts steps but is not needed
  /// to record; it is asked last, unless [askForActivity] is false, and a
  /// refusal changes nothing.
  ///
  /// Each permission is asked at most once per call. After a refusal the
  /// returned readiness is not [TrackingReadiness.canStart], and its
  /// [TrackingReadiness.nextAction] names what is missing.
  Future<TrackingReadiness> prepareToRecord({
    required FutureOr<bool> Function() explainBackground,
    bool askForActivity = true,
  }) async {
    final asked = <TrackingReadinessAction>{};
    var readiness = await checkReadiness();
    while (true) {
      final action = readiness.nextAction;
      if (action == TrackingReadinessAction.requestActivityRecognition &&
          !askForActivity) {
        return readiness;
      }
      switch (action) {
        case TrackingReadinessAction.explainBackgroundLocation:
          if (!asked.add(action) || !await explainBackground()) {
            return readiness;
          }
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
          // Still missing after it was asked: the user refused.
          if (!asked.add(action)) return readiness;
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

  /// Opens the settings page that fixes what the current session is missing:
  /// the phone's location switch, or this app's permissions.
  ///
  /// The session refreshes by itself when the user comes back.
  Future<TrackingSettingsResult> openSetupSettings() => openSettings(
        currentSession.readiness.nextAction ==
                TrackingReadinessAction.enableLocationServices
            ? TrackingSettingsDestination.locationServices
            : TrackingSettingsDestination.application,
      );
}
