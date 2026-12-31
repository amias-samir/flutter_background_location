import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

import 'route_totals.dart';

/// What the phone does for the open route, in plain words; null while none
/// is open. [needsAttention] is true when the route does not grow as it
/// should, and [action] names the button that leads to the setting at fault.
typedef RecordingLineText = ({
  String text,
  bool needsAttention,
  String? action,
});

RecordingLineText? recordingLine(
  TrackingSessionSnapshot session,
  DateTime now,
) {
  final track = session.currentTrack;
  switch (session.status.lifecycle) {
    case TrackerLifecycle.starting:
      return _line('Starting…');
    case TrackerLifecycle.stopping:
      return _line('Saving the route…');
    case TrackerLifecycle.paused:
      return _line('Paused. Nothing is recorded until you resume.');
    case TrackerLifecycle.interrupted:
    case TrackerLifecycle.failed when track != null:
      return _line(
        session.allowedActions.needsSetup
            ? 'Recording stopped because something is missing. The route so '
                  'far is kept.'
            : 'Recording was interrupted. The route so far is kept; tap '
                  'Resume to go on.',
        needsAttention: true,
      );
    case TrackerLifecycle.tracking when track != null:
      break;
    case TrackerLifecycle.tracking ||
        TrackerLifecycle.idle ||
        TrackerLifecycle.failed:
      return null;
  }
  if (session.captureBlocker case final blocker?) return _blocked(blocker);
  if (session.unsavedFixCount > 0) {
    return _line(
      'Storing ${countOf(session.unsavedFixCount, 'position')} recorded while '
      'the app was closed…',
    );
  }
  final point = session.lastPoint;
  // The newest position of any kind, also one the route left out.
  final newest = point?.capturedAt ?? track.lastPointAt;
  final good = session.lastAcceptedAt;
  if (newest == null || good == null) {
    return session.fixState == TrackingFixState.firstFixTimedOut
        ? _line(
            'No position yet. GPS works best outdoors.',
            needsAttention: true,
          )
        : _line(
            newest == null
                ? 'Searching for GPS…'
                : 'Weak GPS · no good position yet',
          );
  }
  final age = now.difference(newest);
  final silent = session.fixState == TrackingFixState.stale;
  // A still phone reports positions rarely, or not at all, to save power.
  // The route does not grow there, and that is how it should be.
  final still =
      session.status.samplingProfile == SamplingProfile.stationary ||
      (point != null &&
          !point.accepted &&
          point.qualityFlags & TrackPointQualityFlag.duringStop != 0);
  if (still && !silent) {
    return _line('Standing still · last position ${_ago(age)}');
  }
  if (silent || age > const Duration(minutes: 1)) {
    return _line(
      'Searching for GPS · last position ${_ago(age)}',
      needsAttention: true,
    );
  }
  final goodAge = now.difference(good);
  return goodAge > const Duration(minutes: 1)
      ? _line(
          'Weak GPS · last good position ${_ago(goodAge)}',
          needsAttention: true,
        )
      : _line('Last position ${_ago(goodAge)}');
}

RecordingLineText _line(
  String text, {
  bool needsAttention = false,
  String? action,
}) => (text: text, needsAttention: needsAttention, action: action);

/// Why the phone waits, and that nobody has to press Resume.
RecordingLineText _blocked(String blocker) => switch (blocker) {
  CaptureBlocker.locationServicesDisabled => _line(
    'Not recording: location is turned off. The route goes on once it is on '
    'again.',
    needsAttention: true,
    action: 'Open settings',
  ),
  CaptureBlocker.foregroundLocationRequired => _line(
    'Not recording: this app may not use the location. The route goes on '
    'once it may again.',
    needsAttention: true,
    action: 'Open settings',
  ),
  CaptureBlocker.preciseLocationRequired => _line(
    'Not recording: only the approximate location is allowed. The route goes '
    'on with the precise one.',
    needsAttention: true,
    action: 'Open settings',
  ),
  CaptureBlocker.batterySaverStopsLocation => _line(
    'Battery Saver stops the location while the screen is off. Turn it off to '
    'record the whole route.',
    needsAttention: true,
  ),
  _ => _line(
    'Not recording right now. The route goes on by itself.',
    needsAttention: true,
  ),
};

String _ago(Duration age) {
  if (age.inHours >= 1) return '${age.inHours} h ago';
  if (age.inMinutes >= 1) return '${age.inMinutes} min ago';
  return age.inSeconds < 1 ? 'just now' : '${age.inSeconds} s ago';
}

/// [recordingLine] of [session], counting the seconds while it records.
class RecordingLine extends StatefulWidget {
  const RecordingLine({
    super.key,
    required this.session,
    this.onOpenSettings,
    this.clock = DateTime.now,
  });

  final TrackingSessionSnapshot session;

  /// Opens the setting the recording waits for; null while a command runs.
  final VoidCallback? onOpenSettings;
  final DateTime Function() clock;

  @override
  State<RecordingLine> createState() => _RecordingLineState();
}

class _RecordingLineState extends State<RecordingLine> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _updateTick();
  }

  @override
  void didUpdateWidget(RecordingLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updateTick();
  }

  void _updateTick() {
    final recording =
        widget.session.status.lifecycle == TrackerLifecycle.tracking;
    if (!recording) {
      _tick?.cancel();
      _tick = null;
      return;
    }
    _tick ??= Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final line = recordingLine(widget.session, widget.clock());
    if (line == null) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final color = line.needsAttention
        ? theme.colorScheme.error
        : theme.colorScheme.onSurfaceVariant;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                line.needsAttention
                    ? Icons.warning_amber_rounded
                    : Icons.satellite_alt_rounded,
                size: 16,
                color: color,
              ),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                line.text,
                style: theme.textTheme.bodyMedium?.copyWith(color: color),
              ),
            ),
          ],
        ),
        if (line.action case final action?) ...<Widget>[
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.tonal(
              onPressed: widget.onOpenSettings,
              child: Text(action),
            ),
          ),
        ],
      ],
    );
  }
}
