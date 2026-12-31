import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

import 'ui_kit.dart';

/// The phone's activity in plain words.
String activityLabel(TrackingActivityType type) => switch (type) {
  TrackingActivityType.stationary => 'Still',
  TrackingActivityType.walking => 'Walking',
  TrackingActivityType.running => 'Running',
  TrackingActivityType.onBicycle => 'Cycling',
  TrackingActivityType.inVehicle => 'Riding',
  TrackingActivityType.unknown => 'Unknown',
};

/// How each preference reads in its row and in its picker.
abstract final class PreferenceLabels {
  static String accuracy(TrackingAccuracy value) => switch (value) {
    TrackingAccuracy.low => 'Low',
    TrackingAccuracy.medium => 'Medium',
    TrackingAccuracy.high => 'High',
    TrackingAccuracy.precised => 'Precised',
  };

  static String accuracyDetail(TrackingAccuracy value) => switch (value) {
    TrackingAccuracy.low => 'Fewer, coarser fixes; the least battery.',
    TrackingAccuracy.medium => 'Balanced detail and battery.',
    TrackingAccuracy.high => 'Detailed routes; the default.',
    TrackingAccuracy.precised =>
      '3-second navigation-grade updates, fixes within 15 m; the most '
          'battery.',
  };

  static String intent(RouteCaptureIntent value) => switch (value) {
    RouteCaptureIntent.adaptive => 'Adaptive',
    RouteCaptureIntent.walking => 'Walking',
    RouteCaptureIntent.cycling => 'Cycling',
    RouteCaptureIntent.vehicle => 'Vehicle',
  };

  /// How [intent] captures a route at [accuracy], from the configuration
  /// the package resolves for the two: its fix rate while moving and still,
  /// the fixes it keeps, and whether it records stops.
  static String intentDetail(
    RouteCaptureIntent intent,
    TrackingAccuracy accuracy,
  ) {
    final config = TrackingConfig(accuracy: accuracy, captureIntent: intent);
    // High and Precised record at the interval, whatever the distance.
    final byTime =
        accuracy == TrackingAccuracy.high ||
        accuracy == TrackingAccuracy.precised;
    final moving =
        'a fix every ${_every(config.movingInterval)}'
        '${byTime ? '' : ', ${config.movingDistanceFilterMeters} m apart'}'
        '${config.turnCaptureDegrees > 0 ? ' and at each turn' : ''}';
    final keeps =
        'keeps fixes within '
        '${config.maximumAcceptedAccuracyMeters.round()} m';
    final limit = config.maximumAcceptedAccuracyMeters.round();
    final riding = TrackingConfig.defaultMaximumAcceptedAccuracyMeters(
      accuracy,
      RouteCaptureIntent.vehicle,
    ).round();
    final wider = TrackingConfig.defaultMaximumAcceptedAccuracyMeters(
      accuracy,
      RouteCaptureIntent.walking,
    ).round();
    return switch (intent) {
      RouteCaptureIntent.adaptive =>
        'Moving: $moving. Still: slows to every '
            '${_every(config.stationaryInterval)} or '
            '${config.stationaryDistanceFilterMeters} m. Records stops; '
            '$keeps${riding > limit ? ' ($riding m while riding)' : ''}.',
      RouteCaptureIntent.walking || RouteCaptureIntent.cycling =>
        'Always $moving, never slowing when still. '
            '${_capitalized(keeps)}; no stop records. Walking and cycling '
            'capture alike.',
      RouteCaptureIntent.vehicle =>
        'Always $moving, never slowing when still. '
            '${_capitalized(keeps)}'
            '${limit > wider ? ', wider for urban streets' : ''}; no stop '
            'records.',
    };
  }

  /// "5 s", "1 min".
  static String _every(Duration duration) => duration.inSeconds < 60
      ? '${duration.inSeconds} s'
      : '${duration.inMinutes} min';

  static String _capitalized(String text) =>
      '${text[0].toUpperCase()}${text.substring(1)}';

  static String retention(TrackRecordRetentionPolicy value) => switch (value) {
    TrackRecordRetentionPolicy.keepAll => 'Keep all',
    TrackRecordRetentionPolicy.keepLatestOnly => 'Latest only',
  };

  static String retentionDetail(TrackRecordRetentionPolicy value) =>
      switch (value) {
        TrackRecordRetentionPolicy.keepAll =>
          'Every route stays on this phone until you delete it.',
        TrackRecordRetentionPolicy.keepLatestOnly =>
          'A new route deletes the finished ones for good.',
      };

  static String motion(MotionFusionMode value) => switch (value) {
    MotionFusionMode.platformActivityOnly => 'Activity only',
    MotionFusionMode.lowPowerSensorFusion => 'Low-power sensors',
    MotionFusionMode.enhancedSensorFusion => 'Enhanced sensors',
  };

  static String motionDetail(MotionFusionMode value) => switch (value) {
    MotionFusionMode.platformActivityOnly =>
      'The platform\'s activity recognition alone.',
    MotionFusionMode.lowPowerSensorFusion => 'Adds low-power motion sensors.',
    MotionFusionMode.enhancedSensorFusion =>
      'Adds more motion sensors; more battery.',
  };

  static String presentation(MultiDayRoutePresentation value) =>
      switch (value) {
        MultiDayRoutePresentation.separateRecordedParts => 'Separate parts',
        MultiDayRoutePresentation.connectDailyLegs => 'Connect days',
        MultiDayRoutePresentation.continuousPresentation => 'Continuous',
      };

  static String presentationDetail(MultiDayRoutePresentation value) =>
      switch (value) {
        MultiDayRoutePresentation.separateRecordedParts =>
          'Show only what was recorded.',
        MultiDayRoutePresentation.connectDailyLegs =>
          'Join the days with a dashed line.',
        MultiDayRoutePresentation.continuousPresentation =>
          'Join all recorded parts with dashed lines.',
      };
}

/// The preferences for the next route, each showing its current value; a tap
/// opens its picker. The home page leaves them out while a route is open: they
/// only count for the next one.
class TrackingConfigurationControls extends StatelessWidget {
  const TrackingConfigurationControls({
    super.key,
    required this.retention,
    required this.accuracy,
    required this.captureIntent,
    required this.routePresentation,
    required this.motionFusionMode,
    required this.enabled,
    this.showRoutePresentation = true,
    required this.onRetentionChanged,
    required this.onAccuracyChanged,
    required this.onCaptureIntentChanged,
    required this.onRoutePresentationChanged,
    required this.onMotionFusionModeChanged,
  });

  final TrackRecordRetentionPolicy retention;
  final TrackingAccuracy accuracy;
  final RouteCaptureIntent captureIntent;
  final MultiDayRoutePresentation routePresentation;
  final MotionFusionMode motionFusionMode;

  /// False while a command runs.
  final bool enabled;

  /// Whether the app records journeys of several days.
  final bool showRoutePresentation;
  final ValueChanged<TrackRecordRetentionPolicy> onRetentionChanged;
  final ValueChanged<TrackingAccuracy> onAccuracyChanged;
  final ValueChanged<RouteCaptureIntent> onCaptureIntentChanged;
  final ValueChanged<MultiDayRoutePresentation> onRoutePresentationChanged;
  final ValueChanged<MotionFusionMode> onMotionFusionModeChanged;

  /// A row that opens a picker for [values] and reports a changed choice.
  Widget _row<T>(
    BuildContext context, {
    required IconData icon,
    required String label,
    required String description,
    required List<T> values,
    required T selected,
    required String Function(T) labelOf,
    required String Function(T) detailOf,
    required ValueChanged<T> onChanged,
  }) => PreferenceRow(
    icon: icon,
    label: label,
    value: labelOf(selected),
    onTap: enabled
        ? () async {
            final picked = await showPreferencePicker<T>(
              context: context,
              title: label,
              description: description,
              values: values,
              selected: selected,
              labelOf: labelOf,
              detailOf: detailOf,
            );
            if (picked != null && picked != selected) onChanged(picked);
          }
        : null,
  );

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: <Widget>[
      const SectionLabel('For the next route'),
      Card(
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: <Widget>[
            _row(
              context,
              icon: Icons.gps_fixed_rounded,
              label: 'Accuracy',
              description: 'How often and how precisely positions are asked.',
              values: TrackingAccuracy.values,
              selected: accuracy,
              labelOf: PreferenceLabels.accuracy,
              detailOf: PreferenceLabels.accuracyDetail,
              onChanged: onAccuracyChanged,
            ),
            _row(
              context,
              icon: Icons.directions_walk_rounded,
              label: 'Travel mode',
              description:
                  'How each mode records a route at '
                  '${PreferenceLabels.accuracy(accuracy)} accuracy.',
              values: RouteCaptureIntent.values,
              selected: captureIntent,
              labelOf: PreferenceLabels.intent,
              detailOf: (intent) =>
                  PreferenceLabels.intentDetail(intent, accuracy),
              onChanged: onCaptureIntentChanged,
            ),
            ExpansionTile(
              title: const Text('More settings'),
              leading: const Icon(Icons.tune_rounded, size: 20),
              visualDensity: VisualDensity.compact,
              tilePadding: const EdgeInsets.only(left: 16, right: 8),
              shape: const Border(),
              children: <Widget>[
                _row(
                  context,
                  icon: Icons.sensors_rounded,
                  label: 'Motion sensors',
                  description:
                      'More sensors tell better whether the phone moves. They '
                      'never change a position.',
                  values: MotionFusionMode.values,
                  selected: motionFusionMode,
                  labelOf: PreferenceLabels.motion,
                  detailOf: PreferenceLabels.motionDetail,
                  onChanged: onMotionFusionModeChanged,
                ),
                if (showRoutePresentation)
                  _row(
                    context,
                    icon: Icons.route_rounded,
                    label: 'Days on the map',
                    description:
                        'What the map draws where nothing was recorded. Those '
                        'lines never count as distance.',
                    values: MultiDayRoutePresentation.values,
                    selected: routePresentation,
                    labelOf: PreferenceLabels.presentation,
                    detailOf: PreferenceLabels.presentationDetail,
                    onChanged: onRoutePresentationChanged,
                  ),
                _row(
                  context,
                  icon: Icons.history_rounded,
                  label: 'Finished routes',
                  description: 'What happens to them when a new route starts.',
                  values: const <TrackRecordRetentionPolicy>[
                    TrackRecordRetentionPolicy.keepAll,
                    TrackRecordRetentionPolicy.keepLatestOnly,
                  ],
                  selected: retention,
                  labelOf: PreferenceLabels.retention,
                  detailOf: PreferenceLabels.retentionDetail,
                  onChanged: onRetentionChanged,
                ),
              ],
            ),
          ],
        ),
      ),
    ],
  );
}

/// A lifecycle command, and what its button says while it runs.
enum TrackingCommand {
  start('Starting…'),
  pause('Pausing…'),
  resume('Resuming…'),
  endDay('Ending…'),
  complete('Finishing…');

  const TrackingCommand(this.progress);

  final String progress;
}

/// The route's lifecycle actions, only those allowed now, never more than two:
/// Start; Pause or Resume beside Finish; or, between two days, the next day
/// beside Finish. A disabled Start shows while nothing is allowed.
class TrackingActionPanel extends StatelessWidget {
  const TrackingActionPanel({
    super.key,
    required this.canStart,
    required this.canPause,
    required this.canResume,
    required this.canFinish,
    this.finishAsks = false,
    this.enabled = true,
    this.running,
    this.nextDay,
    required this.onStart,
    required this.onPause,
    required this.onResume,
    required this.onFinish,
    this.onStartNextDay,
  });

  final bool canStart;
  final bool canPause;
  final bool canResume;
  final bool canFinish;

  /// Whether Finish first asks what to finish, the day or the journey. Its
  /// label then ends in "…".
  final bool finishAsks;

  /// False while something runs: the buttons stay where they are and wait.
  final bool enabled;

  /// The command that runs; its button says so.
  final TrackingCommand? running;

  /// The day [onStartNextDay] starts, while an open Trip waits for it.
  final int? nextDay;
  final VoidCallback onStart;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onFinish;
  final VoidCallback? onStartNextDay;

  @override
  Widget build(BuildContext context) {
    VoidCallback? ifEnabled(VoidCallback? action) => enabled ? action : null;
    Widget label(String text) =>
        Text(text, maxLines: 1, overflow: TextOverflow.ellipsis);
    String shown(TrackingCommand command, String text) =>
        running == command ? command.progress : text;
    final actions = <Widget>[
      if (nextDay case final day?)
        FilledButton.icon(
          onPressed: ifEnabled(canStart ? onStartNextDay : null),
          icon: const Icon(Icons.wb_sunny_outlined),
          label: label(shown(TrackingCommand.start, 'Start day $day')),
        ),
      if (canPause)
        FilledButton.tonalIcon(
          onPressed: ifEnabled(onPause),
          icon: const Icon(Icons.pause_rounded),
          label: label(shown(TrackingCommand.pause, 'Pause')),
        ),
      if (canResume)
        FilledButton.icon(
          onPressed: ifEnabled(onResume),
          icon: const Icon(Icons.play_arrow_rounded),
          label: label(shown(TrackingCommand.resume, 'Resume')),
        ),
      if (canFinish)
        OutlinedButton.icon(
          onPressed: ifEnabled(onFinish),
          icon: const Icon(Icons.flag_outlined),
          label: label(
            running == TrackingCommand.endDay
                ? TrackingCommand.endDay.progress
                : shown(
                    TrackingCommand.complete,
                    finishAsks ? 'Finish…' : 'Finish',
                  ),
          ),
        ),
    ];
    if (actions.isEmpty) {
      actions.add(
        FilledButton.icon(
          onPressed: ifEnabled(canStart ? onStart : null),
          icon: const Icon(Icons.play_arrow_rounded),
          label: label(shown(TrackingCommand.start, 'Start')),
        ),
      );
    }
    // Large text needs the whole width for each label.
    return usesLargeText(context)
        ? Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: actions,
          )
        : Row(
            spacing: 8,
            children: <Widget>[
              for (final action in actions) Expanded(child: action),
            ],
          );
  }
}

/// A route of another owner still collects locations on this device.
class OwnerConflictCard extends StatelessWidget {
  const OwnerConflictCard({super.key, required this.onResolve});

  final VoidCallback? onResolve;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      color: colors.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.manage_accounts_outlined,
              color: colors.onErrorContainer,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                'Another owner is tracking on this device',
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: colors.onErrorContainer,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            TextButton(
              onPressed: onResolve,
              child: const Text('Pause other session'),
            ),
          ],
        ),
      ),
    );
  }
}
