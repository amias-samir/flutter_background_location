import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

/// Whether positions arrive, in plain words; null while nothing is open.
/// [needsAttention] is true when the route is not growing.
({String text, bool needsAttention})? recordingLine(
  TrackingSessionSnapshot session,
  DateTime now,
) {
  final track = session.currentTrack;
  switch (session.status.lifecycle) {
    case TrackerLifecycle.starting:
      return (text: 'Starting…', needsAttention: false);
    case TrackerLifecycle.stopping:
      return (text: 'Saving the route…', needsAttention: false);
    case TrackerLifecycle.paused:
      return (
        text: 'Paused. Nothing is recorded until you resume.',
        needsAttention: false,
      );
    case TrackerLifecycle.interrupted:
      return (
        text: session.allowedActions.needsSetup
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
  final point = session.lastPoint;
  final last = point != null && point.trackId == track.id
      ? point.capturedAt
      : track.lastPointAt;
  if (last == null) {
    return session.fixState == TrackingFixState.firstFixTimedOut
        ? (
            text: 'No position yet. GPS works best outdoors.',
            needsAttention: true,
          )
        : (text: 'Searching for GPS…', needsAttention: false);
  }
  final age = now.difference(last);
  // A still phone reports positions rarely, or not at all, to save power.
  if (session.status.samplingProfile == SamplingProfile.stationary) {
    return (
      text: 'Standing still · last position ${_ago(age)}',
      needsAttention: false,
    );
  }
  return age > const Duration(minutes: 1)
      ? (
          text: 'Searching for GPS · last position ${_ago(age)}',
          needsAttention: true,
        )
      : (text: 'Last position ${_ago(age)}', needsAttention: false);
}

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
    this.clock = DateTime.now,
  });

  final TrackingSessionSnapshot session;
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
    return Row(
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
    );
  }
}
