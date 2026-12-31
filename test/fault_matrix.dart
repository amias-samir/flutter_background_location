import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'phone_lab.dart';
import 'test_support.dart';

/// One command, tried with every fault at every call to the phone and every
/// write to the database.
final class FaultScenario {
  const FaultScenario(
    this.name, {
    required this.before,
    required this.command,
    this.user = PhoneLab.firstOwner,
    TrackingOwner? userAfterwards,
    this.newInstall = false,
    this.reaches = const <String>{},
  }) : userAfterwards = userAfterwards ?? user;

  final String name;

  /// What happened before, with a phone and a database that work.
  final Future<void> Function(PhoneLab lab) before;

  /// The command. It passes the app whose steps count to `arm`.
  final Future<void> Function(PhoneLab lab, void Function(LabApp app) arm)
      command;

  /// Who gives the command, and still uses the app when it fails.
  final TrackingOwner user;

  /// Who uses the app once the command worked.
  final TrackingOwner userAfterwards;

  /// Whether the app was never opened on this phone.
  final bool newInstall;

  /// Calls to the phone the command must come to, or it tests nothing.
  final Set<String> reaches;
}

enum _Fault {
  callRefused('a call is refused', native: NativeFault.refused),
  callFailed('a call works but fails', native: NativeFault.failedAfterwards),
  callUnanswered('a call is not answered', native: NativeFault.unanswered),
  answerLost('an answer is lost', native: NativeFault.answerLost),
  killedBeforeCall('killed before a call', native: NativeFault.killedBefore),
  killedAfterCall('killed after a call', native: NativeFault.killedAfterwards),
  writeRefused('a write is refused', database: DatabaseFault.refused),
  killedBeforeWrite('killed before a write',
      database: DatabaseFault.killedBefore),
  killedAfterWrite('killed after a write',
      database: DatabaseFault.killedAfterwards),
  phoneSilent('the phone answers nothing for a minute',
      native: NativeFault.unanswered, lasts: true),
  storageFull('the storage is full for a minute',
      database: DatabaseFault.refused, lasts: true),
  serviceRefused('Android refuses the service of a start',
      native: NativeFault.refusedAsFailed, only: _starts),
  serviceFails('the service fails after the start was answered',
      native: NativeFault.failsLater, only: _starts),
  slowStop('the phone takes longer to stop than the app waits',
      native: NativeFault.slow, only: _stops);

  const _Fault(
    this.label, {
    this.native,
    this.database,
    this.lasts = false,
    this.only,
  });

  static const _starts = <String>{'start', 'resume'};
  static const _stops = <String>{'pause', 'stop'};

  final String label;
  final NativeFault? native;
  final DatabaseFault? database;

  /// Whether every later step fails as well, until a minute later.
  final bool lasts;

  /// The calls this fault means anything for; null for every call and write.
  final Set<String>? only;
}

/// Tests every fault at every step of [scenario]. After each one the phone,
/// the database and the screen must agree, no fix may be lost, nothing may
/// run later that was refused, and the user must be able to go on.
void runFaultMatrix(FaultScenario scenario) {
  group(scenario.name, () {
    for (final fault in _Fault.values) {
      test(fault.label, () async {
        final problems = <String>[];
        final reached = <String>{};
        var step = 0;
        while (true) {
          final name = await _tryStep(scenario, fault, step, problems);
          if (name == null) break;
          reached.add(name);
          step += 1;
        }
        if (fault.only case final only?) {
          // Not every command starts or stops the phone. One that must is
          // tried with these faults, or they test nothing.
          expect(reached, containsAll(scenario.reaches.intersection(only)));
        } else {
          expect(step, greaterThan(0), reason: 'No step was reached.');
        }
        if (fault.native != null && fault.only == null && !fault.lasts) {
          // A command that asks the phone something else than it should
          // would pass every fault at the calls it no longer makes.
          expect(
            scenario.reaches,
            isNotEmpty,
            reason: 'Name the calls this scenario must come to. It came to '
                '$reached.',
          );
          expect(reached, containsAll(scenario.reaches));
        }
        expect(problems, isEmpty, reason: '\n${problems.join('\n')}');
        // One run for every step: a database that is made anew has sixty.
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  });
}

/// Time in which a command returns when one call takes 30 ms to time out; the
/// longest takes a third of it. Counted in turns of 10 ms: a busy computer
/// makes each of them longer, and the command gets the time it lacks.
const _longestCommand = Duration(seconds: 1);

/// Completes when [_longestCommand] is over, or soon after [ended] says that
/// nobody waits any more.
Future<void> _timeIsUp(bool Function() ended) async {
  const turn = Duration(milliseconds: 10);
  for (var spent = Duration.zero; spent < _longestCommand; spent += turn) {
    await Zone.root.run(() => Future<void>.delayed(turn));
    if (ended()) return;
  }
}

/// Tries [fault] at one step and says which it was; null when the command has
/// fewer steps.
Future<String?> _tryStep(
  FaultScenario scenario,
  _Fault fault,
  int step,
  List<String> problems,
) async {
  String? reached;
  await PhoneLab.run(newInstall: scenario.newInstall, (lab) async {
    await scenario.before(lab);
    var steps = 0;
    T? injected<T>(String name, T? value) {
      if (reached != null) return fault.lasts ? value : null;
      if (!(fault.only?.contains(name) ?? true)) return null;
      if (steps++ != step) return null;
      reached = name;
      return value;
    }

    // As Android does, the phone delivers one more fix while it ends a
    // recording: the one Play services held back.
    lab.device.whileStopping = (asked) {
      if (asked == 0 && lab.device.capturing) lab.recordFix();
    };
    final interrupted = await _interrupted(lab);
    final carriedOut = lab.device.carriedOut.length;
    final killed = lab.killed;
    Object? error;
    final command = scenario.command(lab, (app) {
      if (fault.native != null) {
        app.tracker.faultFor = (call) => injected(call, fault.native);
      } else {
        app.database.faultFor = (write) => injected(write, fault.database);
      }
    }).then<void>((_) {}, onError: (Object thrown) => error = thrown);
    var returned = false;
    await Future.any<void>(<Future<void>>[
      Future.any<void>(<Future<void>>[command, killed])
          .then<void>((_) => returned = true),
      _timeIsUp(() => returned),
    ]);

    void problem(String text) => problems.add('step $step, $reached: $text');
    if (!returned) {
      return problem('it never returned after ${lab.app.tracker.calls}');
    }
    await lab.settle();
    if (reached == null) return;

    try {
      await _checkAftermath(
        lab,
        fault: fault,
        reached: reached!,
        serviceRestarts: step.isEven,
        error: error,
        owner: error == null && lab.isAppRunning
            ? scenario.userAfterwards
            : scenario.user,
        succeeded: error == null && lab.isAppRunning,
        interruptedBefore: interrupted,
        carriedOutBefore: carriedOut,
        problem: problem,
      );
    } on Object catch (thrown, stack) {
      problem('$thrown\n$stack');
    }
  });
  return reached;
}

Future<void> _checkAftermath(
  PhoneLab lab, {
  required _Fault fault,
  required String reached,
  required bool serviceRestarts,
  required Object? error,
  required TrackingOwner owner,
  required bool succeeded,
  required Set<Object?> interruptedBefore,
  required int carriedOutBefore,
  required void Function(String text) problem,
}) async {
  if (error != null && error is! TrackingException) {
    problem('it threw ${error.runtimeType}, which no host can handle by code: '
        '$error');
  }
  final kept = await _keptCommands(lab);
  // A phone that accepted a pause or stop carries it out within seconds,
  // whether the app still waits for it or not.
  lab.device.finishStopping();
  await lab.settle();
  final stateWhenAnswered = lab.device.state;
  if (fault.lasts) {
    if (lab.device.capturing) lab.recordFix();
    if (lab.app.isOpen) await lab.elapse(const Duration(minutes: 1));
    lab.app.tracker.faultFor = null;
    lab.app.database.faultFor = null;
  }
  if (!lab.isAppRunning) {
    // Android starts the service of a killed app again, or it does not.
    if (serviceRestarts) lab.device.restartService();
    if (lab.device.capturing) lab.recordFix();
    await lab.open(owner: owner);
    await lab.settle();
  } else if (!lab.app.isOpen) {
    // Without a storage, or with a phone that says nothing at all, it cannot.
    // Nor while the phone does not say where the route database is: it may
    // be moving the file, and a second one at the old place would split the
    // routes in two.
    if (fault.native != null &&
        !fault.lasts &&
        reached != 'prepareRouteDatabase') {
      problem('the app did not open: $error');
    }
    await lab.open(owner: owner);
    await lab.settle();
  }
  await _checkTruth(
    lab,
    (text) => problem('at once: $text'),
    settled: false,
  );

  await lab.elapse(const Duration(minutes: 2));
  if (error != null && lab.device.state != stateWhenAnswered) {
    problem('$error, yet the phone went from $stateWhenAnswered to '
        '${lab.device.state} later');
  }
  await _checkTruth(lab, (text) => problem('later: $text'));
  await _checkTotals(lab, (text) => problem('later: $text'));
  await _checkNothingPending(lab, problem);
  // An upload keeps the phone awake and lets it go when it is over, however
  // it ended. A hold the app could not hand back, or never learnt of, ends
  // by the phone's own limit.
  final handedBack = !reached.endsWith('Processor') &&
      !(fault.lasts && fault.native != null) &&
      !(lab.uploader?.hangs ?? false);
  if (handedBack && lab.app.tracker.processorHolds.isNotEmpty) {
    problem('the phone is still kept awake for an upload');
  }
  await _checkPrivacy(lab, problem);
  // What the user asked for and the phone did is what is stored: a route the
  // phone paused or stopped on command is not one that broke off, when the
  // command worked or the app kept it to finish it.
  final ended = <String>{
    for (final done in lab.device.carriedOut.skip(carriedOutBefore))
      done.substring(done.indexOf(':') + 1),
  };
  for (final id in (await _interrupted(lab)).difference(interruptedBefore)) {
    if (ended.contains(id) && (succeeded || kept.contains(id))) {
      problem('the phone ended $id as it was told, stored as interrupted');
    }
  }

  final before = await _trackStates(lab);
  final recorded = lab.device.isTracking;
  lab.kill();
  if (recorded) lab.device.restartService();
  if (lab.device.capturing) lab.recordFix();
  await lab.open(owner: owner);
  await lab.settle();
  final after = await _trackStates(lab);
  if (after != before) problem('a restart changed $before to $after');
  await _checkTruth(lab, (text) => problem('restarted: $text'));
  await _checkNothingPending(lab, problem);
  await _checkPrivacy(lab, problem);

  await _goOn(lab, owner, problem);
}

/// The phone, the database and the screen agree, once what failed was tried
/// again ([settled]).
Future<void> _checkTruth(
  PhoneLab lab,
  void Function(String text) problem, {
  bool settled = true,
}) async {
  final device = lab.device;
  final session = lab.session;
  final shown = session.status.lifecycle;
  if (!await lab.hasRouteTables) {
    // The phone moved a damaged database away and the new one could not be
    // made yet. The app tries again; until then nothing may be lost.
    if (settled) problem('the route database was not made again');
    final lost = await lab.lostFixes();
    if (lost.isNotEmpty) problem('lost $lost');
    return;
  }
  final active = <Object?>[
    for (final row in await lab.query(
      "SELECT id FROM tracks WHERE status IN ('starting', 'active', "
      "'stopping')",
    )) ...<Object?>[row['id']],
  ];
  if (!settled) {
    // The app asks again a second later. Until then it must not claim that
    // something records.
    if (!device.isTracking && session.isRecordingNow) {
      problem('nothing records, the app shows it');
    }
  } else if (device.isTracking) {
    if (active.length != 1 || active.single != device.trackId) {
      problem('the phone records ${device.trackId}, stored active: $active');
    }
    if (shown != TrackerLifecycle.tracking ||
        session.isRecordingNow != device.capturing ||
        session.captureBlocker != device.blocker) {
      problem('the phone records: ${device.capturing}, blocker: '
          '${device.blocker}; the app shows ${shown.name}, recording: '
          '${session.isRecordingNow}, blocker: ${session.captureBlocker}');
    }
    if (session.currentTrack?.id != device.trackId) {
      problem('the phone records ${device.trackId}, the app shows '
          '${session.currentTrack?.id}');
    }
    for (final row in await lab.query(
      'SELECT configuration_json AS settings FROM tracks WHERE id = ?',
      <Object?>[device.trackId],
    )) {
      if (jsonEncode(jsonDecode(row['settings']! as String)) !=
          jsonEncode(device.config!.toMap())) {
        problem('the phone records with other settings than the route has');
      }
    }
  } else {
    if (active.isNotEmpty) problem('nothing records, stored active: $active');
    if (session.isRecordingNow) problem('nothing records, the app shows it');
  }
  if (settled) await _checkTrip(lab, problem);
  final actions = session.allowedActions;
  if (actions.commandInProgress) problem('stuck in ${shown.name}');
  if (!actions.canStartNew &&
      !actions.canPause &&
      !actions.canResume &&
      !actions.canComplete &&
      !actions.needsSetup) {
    problem('no button works');
  }
  final open = await lab.query(
    'SELECT track_id FROM track_segments WHERE ended_at IS NULL',
  );
  if (open.length != active.length) {
    problem('${open.length} open segments for ${active.length} active routes');
  }
  final lost = await lab.lostFixes();
  if (lost.isNotEmpty) problem('lost $lost');
  final left = await lab.query(
    'SELECT COUNT(*) AS points FROM track_points WHERE track_id NOT IN '
    '(SELECT id FROM tracks)',
  );
  if (left.isNotEmpty && left.single['points'] != 0) {
    problem('${left.single['points']} points of a route that is gone');
  }
  final unasked = await lab.uploadedUnasked();
  if (unasked.isNotEmpty) {
    problem('stored as uploaded, but the server never took $unasked');
  }
  final recorded = lab.recorded.keys.toList();
  final newest = <Object?, int>{};
  for (final row in await lab.query(
    'SELECT track_id, native_event_id AS id FROM track_points '
    'ORDER BY track_id, sequence',
  )) {
    final track = row['track_id'];
    final position = recorded.indexOf(row['id']! as String);
    if (position < (newest[track] ?? -1)) {
      problem('${row['id']} is stored after a later fix');
    }
    newest[track] = position;
  }
}

/// The totals each write kept up to date are what a full recalculation
/// gives, for every route, whatever was cut off on the way.
Future<void> _checkTotals(
  PhoneLab lab,
  void Function(String text) problem,
) async {
  if (!lab.app.isOpen || !lab.app.repository.isOpen) return;
  if (!await lab.hasRouteTables) return;
  final routes = <String>[
    for (final row in await lab.query('SELECT id FROM tracks ORDER BY rowid'))
      row['id']! as String,
  ];
  for (final difference in await totalsThatDiffer(lab.app.repository, routes)) {
    problem('totals of $difference');
  }
}

/// The session shows the Trip that is stored as open, and no other.
Future<void> _checkTrip(
  PhoneLab lab,
  void Function(String text) problem,
) async {
  final track = lab.session.currentTrack;
  final owner = lab.tracking.currentOwner;
  final open = track == null
      ? await lab.query(
          "SELECT id FROM trips WHERE status = 'suspended' AND user_id = ? "
          'AND organization_id = ? ORDER BY started_at DESC LIMIT 1',
          <Object?>[owner.userId, owner.organizationId],
        )
      : await lab.query(
          'SELECT trips.id FROM trips JOIN trip_operations AS started '
          'ON started.trip_id = trips.id '
          "AND started.operation_type IN ('start', 'continueTrip') "
          'WHERE trips.current_leg_track_id = ? LIMIT 1',
          <Object?>[track.id],
        );
  final stored = open.isEmpty ? null : open.first['id'];
  if (lab.session.currentTrip?.id != stored) {
    problem('the open Trip is $stored, the app shows '
        '${lab.session.currentTrip?.id}');
  }
}

Future<void> _checkNothingPending(
  PhoneLab lab,
  void Function(String text) problem,
) async {
  final commands = await lab.query(
    'SELECT command_type FROM pending_tracking_commands',
  );
  if (commands.isNotEmpty) problem('still pending: $commands');
  final operations = await lab.query(
    'SELECT operation_type, stage FROM trip_operations '
    'WHERE completed_at IS NULL',
  );
  if (operations.isNotEmpty) problem('unfinished: $operations');
  final settings =
      await lab.query('SELECT stage FROM pending_configuration_updates');
  if (settings.isNotEmpty) problem('settings half applied: $settings');
}

Future<void> _checkPrivacy(
  PhoneLab lab,
  void Function(String text) problem,
) async {
  final seen = await lab.privateTextSeen();
  if (seen.isNotEmpty) problem('the text of the error is in $seen');
}

/// The routes whose command the app kept, to finish it later.
Future<Set<Object?>> _keptCommands(PhoneLab lab) async {
  // A first opening that failed left no tables.
  final tables = await lab.query(
    "SELECT name FROM sqlite_master WHERE name IN "
    "('pending_tracking_commands', 'trip_operations')",
  );
  if (tables.length < 2) return const <Object?>{};
  return <Object?>{
    for (final row in await lab.query(
      'SELECT track_id AS id FROM pending_tracking_commands UNION '
      'SELECT leg_track_id FROM trip_operations WHERE completed_at IS NULL',
    ))
      row['id'],
  };
}

Future<Set<Object?>> _interrupted(PhoneLab lab) async => <Object?>{
      // A new install has no database yet.
      if (File(lab.databasePath).existsSync())
        for (final row in await lab.query(
          "SELECT id FROM tracks WHERE status = 'interrupted'",
        ))
          row['id'],
    };

Future<String> _trackStates(PhoneLab lab) async => <String>[
      for (final row in await lab.query(
        'SELECT id, status FROM tracks ORDER BY rowid',
      ))
        '${row['id']} ${row['status']}',
    ].join(', ');

/// The user ends the route, if there is one, and records another.
Future<void> _goOn(
  PhoneLab lab,
  TrackingOwner owner,
  void Function(String text) problem,
) async {
  if (lab.device.blocker != null) {
    lab.device.setBlocker(null);
    await lab.settle();
    await _checkTruth(lab, (text) => problem('with access again: $text'));
  }
  final current = lab.session.currentTrack;
  if (current != null && !current.isTerminal) {
    if (!lab.session.allowedActions.canComplete) problem('cannot complete');
    await lab.tracking.completeCurrentTrack();
  }
  if (!lab.session.allowedActions.canStartNew) problem('cannot start');
  await lab.tracking.startNewTrack(
    TrackStartRequest(owner: owner, routeId: 'next'),
  );
  lab.recordFix();
  await lab.tracking.completeCurrentTrack();
  await lab.settle();
  await _checkTruth(lab, (text) => problem('in the end: $text'));
  await _checkTotals(lab, (text) => problem('in the end: $text'));
  await _checkNothingPending(lab, problem);
  if (lab.device.journal.isNotEmpty) {
    problem('${lab.device.journal.length} fixes stay on the phone');
  }
  final aside =
      await lab.query('SELECT event_id FROM quarantined_native_events');
  if (aside.isNotEmpty) problem('${aside.length} fixes were set aside');
}
