import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

const _owner = TrackingOwner(userId: 'emulator', organizationId: 'checks');

/// The app that `tool/emulator/android_checks.dart` starts, kills and reads.
///
/// It opens the package as every app does, runs the command the script leaves
/// in one file, and writes what a user would see to another: no coordinates,
/// only states and counts.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ColoredBox(color: Color(0xFF1E6B52)));
  final files = '${Directory.systemTemp.parent.path}/files';
  final commands = File('$files/checks_command');
  final state = File('$files/checks_state.json');

  final opening = Stopwatch()..start();
  final tracking = await TrackingClient.open(owner: _owner);
  final openedMs = opening.elapsedMilliseconds;
  final statuses = <String>{};
  tracking.sessionStream.listen((session) {
    final track = session.currentTrack;
    if (track != null) statuses.add(track.status.name);
  });

  String? done;
  String? error;
  while (true) {
    if (commands.existsSync()) {
      done = commands.readAsStringSync().trim();
      commands.deleteSync();
      error = null;
      try {
        await _run(tracking, done.split(' ').first);
      } on Object catch (thrown) {
        error = '$thrown';
      }
    }
    final values = <String, Object?>{
      'pid': pid,
      'writtenAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'openedMs': openedMs,
      'command': done,
      'error': error,
      'seenStatuses': statuses.toList(),
      ...await _seen(tracking),
    };
    File('${state.path}.new')
      ..writeAsStringSync(jsonEncode(values), flush: true)
      ..renameSync(state.path);
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

Future<void> _run(TrackingController tracking, String command) async {
  switch (command) {
    case 'start':
      await tracking.startNewTrack(const TrackStartRequest(owner: _owner));
    case 'pause':
      await tracking.pauseCurrentTrack();
    case 'resume':
      await tracking.resumeCurrentTrack();
    case 'settings':
      await (tracking as TrackingConfigurationController).updateTrackingConfig(
        const TrackingConfig(accuracy: TrackingAccuracy.medium),
      );
    case 'complete':
      await tracking.completeCurrentTrack();
    default:
      throw ArgumentError.value(command, 'command');
  }
}

/// The longest time between two of the last [count] fixes of the newest part,
/// in seconds.
int _longestGap(TrackBundle? bundle, int count) {
  var longest = 0;
  DateTime? before;
  final points = bundle?.segments.lastOrNull?.points ?? <TrackPoint>[];
  for (final point in points.skip(max(0, points.length - count))) {
    final at = point.capturedAt;
    if (before != null) longest = max(longest, at.difference(before).inSeconds);
    before = at;
  }
  return longest;
}

/// How many fixes were held back for each reason, and with which activity.
Map<String, int> _heldBecause(TrackBundle? bundle) {
  final reasons = <String, int>{};
  if (bundle == null) return reasons;
  for (final point in bundle.segments.expand((part) => part.points)) {
    if (point.accepted) continue;
    final reason = '${point.rejectionReason}/${point.activityType.name}';
    reasons[reason] = (reasons[reason] ?? 0) + 1;
  }
  return reasons;
}

Future<Map<String, Object?>> _seen(TrackingController tracking) async {
  final session = tracking.currentSession;
  final actions = session.allowedActions;
  final newest = await tracking.listTrackPage(TrackQuery(limit: 1));
  final route = newest.items.firstOrNull;
  final bundle = route == null
      ? null
      : await tracking.loadTrackBundle(route.id);
  final health = (tracking as TrackingDiagnosticsController).currentHealth;
  return <String, Object?>{
    'lifecycle': session.status.lifecycle.name,
    'recording': session.isRecordingNow,
    'blocker': session.captureBlocker,
    'canPause': actions.canPause,
    'canResume': actions.canResume,
    'canComplete': actions.canComplete,
    'unsaved': session.unsavedFixCount,
    'route': route?.id,
    'status': route?.status.name,
    'accuracy': route?.config.accuracy.name,
    'segments': bundle?.segments.length,
    'accepted': route?.acceptedPointCount,
    'readings': bundle?.segments
        .expand((part) => part.points)
        .expand((point) => point.activityReadings)
        .length,
    'recentGap': _longestGap(bundle, 4),
    'held': route?.rejectedPointCount,
    'heldBecause': _heldBecause(bundle),
    'captures': <String?>{
      if (bundle != null)
        for (final part in bundle.segments)
          for (final point in part.points) point.captureGenerationId,
    }.length,
    'newestFixAt': switch (route?.lastPointAt) {
      final time? => time.millisecondsSinceEpoch ~/ 1000,
      null => null,
    },
    'issues': <String>[for (final issue in health.issues) issue.code],
  };
}
