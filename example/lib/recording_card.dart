import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

import 'messages.dart';
import 'recording_line.dart';
import 'route_totals.dart';
import 'tracking_controls.dart';
import 'ui_kit.dart';

/// The open route: how far, how long, which day of the journey, and whether
/// positions are arriving. Everything else is folded away under Details.
class RecordingCard extends StatelessWidget {
  const RecordingCard({
    super.key,
    required this.session,
    required this.track,
    this.totals,
    this.onOpenSettings,
    this.showDiagnostics = true,
  });

  final TrackingSessionSnapshot session;

  /// The route [session] is about.
  final Track track;

  /// The route's stored totals, once they are read.
  final RouteTotals? totals;

  /// Opens the setting a waiting recording needs; null while a command runs.
  final VoidCallback? onOpenSettings;

  /// Whether the details include the capture diagnostics.
  final bool showDiagnostics;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final muted = theme.textTheme.bodyMedium?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final (label, tone) = _status(colors);
    final totals = this.totals;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: AnnouncedStatus(label: label, color: tone),
                  ),
                ),
                const SizedBox(width: 8),
                if (session.currentTrip case final trip?)
                  Text(
                    'Day ${trip.dayNumber}',
                    style: theme.textTheme.titleMedium,
                  ),
              ],
            ),
            const SizedBox(height: 12),
            Text(
              routeName(track.routeId) ?? 'Your route',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            Text('since ${clockTime(track.startedAt)}', style: muted),
            const SizedBox(height: 8),
            _BigDistance(
              totals?.displayDistanceMeters ?? track.totalDistanceMeters,
            ),
            const SizedBox(height: 12),
            // Each figure as wide as it is, on a second line with large text.
            Wrap(
              spacing: 24,
              runSpacing: 12,
              children: <Widget>[
                StatTile(
                  value: totals == null ? '—' : hoursMinutes(totals.recording),
                  label: 'Time',
                  icon: Icons.timer_outlined,
                  large: true,
                ),
                StatTile(
                  value: totals == null ? '—' : '${totals.stopCount}',
                  label: 'Stops',
                  icon: Icons.local_parking_rounded,
                  large: true,
                ),
                if (totals?.stepCount case final steps?)
                  StatTile(
                    value: '$steps',
                    label: 'Steps',
                    icon: Icons.directions_walk_rounded,
                    large: true,
                  ),
              ],
            ),
            const SizedBox(height: 12),
            RecordingLine(session: session, onOpenSettings: onOpenSettings),
            _Details(session: session, showDiagnostics: showDiagnostics),
          ],
        ),
      ),
    );
  }

  /// What the phone does for the route, in a word or two.
  (String, Color) _status(ColorScheme colors) =>
      switch (session.status.lifecycle) {
        // The route is open, but the phone waits, for example for its
        // location to be turned on again.
        TrackerLifecycle.tracking when !session.isRecordingNow => (
          'Not recording',
          colors.error,
        ),
        TrackerLifecycle.tracking => ('Recording', colors.primary),
        TrackerLifecycle.starting => ('Starting', colors.secondary),
        TrackerLifecycle.stopping => ('Saving', colors.secondary),
        TrackerLifecycle.paused => ('Paused', colors.tertiary),
        TrackerLifecycle.interrupted => ('Interrupted', colors.error),
        TrackerLifecycle.failed => ('Stopped', colors.error),
        TrackerLifecycle.idle => ('Not recording', colors.secondary),
      };
}

/// "12.34 km", as large as the card allows.
class _BigDistance extends StatelessWidget {
  const _BigDistance(this.meters);

  final double meters;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final number = (meters / 1000).toStringAsFixed(2);
    return Semantics(
      container: true,
      label: 'Distance $number kilometres',
      excludeSemantics: true,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text.rich(
          TextSpan(
            text: number,
            style: theme.textTheme.displayLarge?.copyWith(
              fontWeight: FontWeight.w600,
              // The digits keep their place while the number grows.
              fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
            ),
            children: <InlineSpan>[
              TextSpan(
                text: ' km',
                style: theme.textTheme.headlineSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          maxLines: 1,
        ),
      ),
    );
  }
}

/// How the route is recorded and what the phone senses, folded away.
class _Details extends StatelessWidget {
  const _Details({required this.session, required this.showDiagnostics});

  final TrackingSessionSnapshot session;
  final bool showDiagnostics;

  @override
  Widget build(BuildContext context) {
    final config = session.currentTrack?.config;
    final point = session.lastPoint;
    final accuracy = point?.horizontalAccuracy;
    final activity = session.activity;
    final evidence = session.motionEvidence;
    final figures = <(String, String)>[
      if (config != null) ...<(String, String)>[
        ('Accuracy', PreferenceLabels.accuracy(config.accuracy)),
        ('Travel mode', PreferenceLabels.intent(config.captureIntent)),
      ],
      ('Position within', accuracy == null ? '—' : '${accuracy.round()} m'),
      ('Activity', activityLabel(activity.type)),
      if (showDiagnostics) ...<(String, String)>[
        (
          'Confidence',
          activity.evidenceState == ActivityEvidenceState.fresh
              ? '${activity.confidence}%'
              : activity.evidenceState.name,
        ),
        ('Motion', evidence?.state.name ?? '—'),
        ('Profile', session.status.samplingProfile.name),
        ('Fix', session.fixState.name),
        ('Sequence', '${point?.sequence ?? '—'}'),
        ('Mock', point?.mockAssessment.name ?? '—'),
      ],
    ];
    return ExpansionTile(
      title: const Text('Details'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 12),
      shape: const Border(),
      children: <Widget>[
        StatGrid(
          columns: 2,
          children: <Widget>[
            for (final (label, value) in figures)
              StatTile(value: value, label: label),
          ],
        ),
      ],
    );
  }
}

/// What the home page says while no route is open and nothing is missing.
class ReadyCard extends StatelessWidget {
  const ReadyCard({super.key});

  @override
  Widget build(BuildContext context) => const _NoticeCard(
    icon: Icons.route_rounded,
    title: 'Ready to record',
    message:
        'Press Start and put the phone away. The route goes on while the '
        'screen is locked, until you press Finish.',
  );
}

/// A journey whose last day has ended: the next day can start, or the whole
/// journey can be finished. The buttons for both are in the bottom bar.
class BetweenDaysCard extends StatelessWidget {
  const BetweenDaysCard({
    super.key,
    required this.trip,
    required this.onStartNewTrip,
  });

  final CurrentTrip trip;

  /// Null while a command runs, or while something is missing.
  final VoidCallback? onStartNewTrip;

  @override
  Widget build(BuildContext context) => _NoticeCard(
    icon: Icons.bedtime_outlined,
    title: 'Day ${trip.dayNumber} has ended',
    message: '${routeName(trip.routeId) ?? 'Your Trip'} is still open.',
    action: TextButton(
      onPressed: onStartNewTrip,
      child: const Text('Start a new Trip instead'),
    ),
  );
}

/// What the user should hear about although nothing on this page asks for
/// it: a phone that is full, routes that were lost, a setting that may end a
/// recording. [notice] comes from [healthNotice].
class HealthNoticeCard extends StatelessWidget {
  const HealthNoticeCard({
    super.key,
    required this.notice,
    this.onOpenSettings,
  });

  final HealthNotice notice;

  /// Opens the app's settings; null while a command runs.
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final urgent = notice.urgent;
    return Card(
      margin: EdgeInsets.zero,
      color: urgent ? colors.errorContainer : null,
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 12, 16, notice.opensSettings ? 4 : 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  urgent
                      ? Icons.warning_amber_rounded
                      : Icons.info_outline_rounded,
                  color: urgent ? colors.onErrorContainer : colors.primary,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    notice.text,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: urgent
                          ? colors.onErrorContainer
                          : colors.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
            if (notice.opensSettings)
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: onOpenSettings,
                  child: const Text('Open settings'),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _NoticeCard extends StatelessWidget {
  const _NoticeCard({
    required this.icon,
    required this.title,
    required this.message,
    this.action,
  });

  final IconData icon;
  final String title;
  final String message;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: EdgeInsets.fromLTRB(16, 16, 16, action == null ? 16 : 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(icon, color: colors.primary),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        message,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (action case final action?)
              Align(alignment: Alignment.centerRight, child: action),
          ],
        ),
      ),
    );
  }
}
