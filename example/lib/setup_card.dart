import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

/// What the user has to do next before a route can start or resume, in
/// plain words.
@immutable
final class SetupStep {
  const SetupStep(this.icon, this.title, this.reason, this.action);

  final IconData icon;
  final String title;

  /// Why recording needs it.
  final String reason;

  /// The button's label; null when nothing can be done on this phone.
  final String? action;

  /// The next step of [readiness]; null when recording can start.
  static SetupStep? of(TrackingReadiness readiness) {
    if (readiness.canStart) return null;
    final always = defaultTargetPlatform == TargetPlatform.iOS
        ? 'Always'
        : 'Allow all the time';
    final background =
        'A route goes on while the screen is locked, so choose '
        '"$always".';
    final issue = readiness.issues.firstWhere((issue) => issue.blocking);
    return switch (readiness.nextAction) {
      TrackingReadinessAction.requestForegroundLocation
          when issue.code == 'precise_location_required' =>
        const SetupStep(
          Icons.gps_not_fixed_rounded,
          'Allow the precise location',
          'An approximate position is too rough to draw a route.',
          'Allow',
        ),
      TrackingReadinessAction.requestForegroundLocation => const SetupStep(
        Icons.location_on_outlined,
        'Allow location',
        'The app records your route from this phone\'s location.',
        'Allow',
      ),
      TrackingReadinessAction.explainBackgroundLocation ||
      TrackingReadinessAction.requestBackgroundLocation => SetupStep(
        Icons.my_location_rounded,
        'Allow location in the background',
        background,
        'Allow',
      ),
      TrackingReadinessAction.requestNotification => const SetupStep(
        Icons.notifications_outlined,
        'Allow notifications',
        'Android shows a notification while a route is recording.',
        'Allow',
      ),
      TrackingReadinessAction.enableLocationServices => const SetupStep(
        Icons.location_off_outlined,
        'Turn on location',
        'Location is turned off on this phone.',
        'Open settings',
      ),
      TrackingReadinessAction.enablePreciseLocation => const SetupStep(
        Icons.gps_not_fixed_rounded,
        'Turn on precise location',
        'An approximate position is too rough to draw a route.',
        'Open settings',
      ),
      TrackingReadinessAction.openAppSettings => switch (issue.code) {
        'background_location_requires_settings' => SetupStep(
          Icons.my_location_rounded,
          'Allow location in the background',
          '$background You can change it only in the settings.',
          'Open settings',
        ),
        'notification_permission_requires_settings' => const SetupStep(
          Icons.notifications_off_outlined,
          'Notifications are blocked',
          'Android shows a notification while a route is recording. You can '
              'allow it only in the settings.',
          'Open settings',
        ),
        'background_restricted' => const SetupStep(
          Icons.battery_alert_outlined,
          'Lift the battery restriction',
          'Battery use is set to "Restricted", so the phone would stop the '
              'recording soon after it starts. Choose "Optimized" or '
              '"Unrestricted" in the settings.',
          'Open settings',
        ),
        _ => const SetupStep(
          Icons.location_disabled_rounded,
          'Location is blocked for this app',
          'You can allow it only in the settings.',
          'Open settings',
        ),
      },
      TrackingReadinessAction.none ||
      TrackingReadinessAction.requestActivityRecognition ||
      TrackingReadinessAction.unsupported ||
      TrackingReadinessAction.unknown => const SetupStep(
        Icons.phonelink_erase_rounded,
        'This phone cannot record routes',
        'It does not support location in the background.',
        null,
      ),
    };
  }
}

/// The next setup step with its reason and one button.
class SetupCard extends StatelessWidget {
  const SetupCard({super.key, required this.step, required this.onAction});

  final SetupStep step;

  /// Null while a command runs.
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      color: colors.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(step.icon, color: colors.onPrimaryContainer),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        step.title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: colors.onPrimaryContainer,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        step.reason,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (step.action case final action?) ...<Widget>[
              const SizedBox(height: 12),
              FilledButton(onPressed: onAction, child: Text(action)),
            ],
          ],
        ),
      ),
    );
  }
}
