import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'phone_lab.dart';

Future<void> _record(PhoneLab lab, TrackingOwner owner, int fixes) async {
  await lab.tracking.startNewTrack(TrackStartRequest(owner: owner));
  for (var i = 0; i < fixes; i += 1) {
    lab.recordFix();
  }
  await lab.settle();
}

/// The phone or the storage fails, or the app is killed, at every single step
/// of erasing a person who is recording.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<bool> tryStep(
    int step, {
    NativeFault? native,
    DatabaseFault? database,
    required List<String> problems,
  }) async {
    String? reached;
    await PhoneLab.run((lab) async {
      void problem(String text) => problems.add('step $step, $reached: $text');
      await lab.open(owner: PhoneLab.secondOwner);
      await _record(lab, PhoneLab.secondOwner, 3);
      await lab.tracking.completeCurrentTrack();
      await lab.open();
      await _record(lab, PhoneLab.firstOwner, 3);
      await lab.tracking.completeCurrentTrack();
      await _record(lab, PhoneLab.firstOwner, 3);
      lab.recordFix();
      File(lab.databasePath).copySync('${lab.databasePath}.damaged');

      final routes = <Object?>{
        for (final row in await lab.query(
          'SELECT id FROM tracks WHERE user_id = ?',
          <Object?>[PhoneLab.firstOwner.userId],
        ))
          row['id'],
      };

      var steps = 0;
      T? injected<T>(String name, T fault) {
        if (reached != null || steps++ != step) return null;
        reached = name;
        return fault;
      }

      if (native != null) {
        lab.app.tracker.faultFor = (call) => injected(call, native);
      } else {
        lab.app.database.faultFor = (write) => injected(write, database!);
      }

      Future<List<String>> traces() async => <String>[
            ...await lab.placesOf(PhoneLab.firstOwner.userId),
            // What the phone itself keeps: its preference files name no route
            // of the person, and the days it counted say when they recorded.
            if (lab.device.namedRoutes.any(routes.contains))
              "the phone's preferences (${lab.device.state}, session "
                  "${lab.device.trackId}, steps "
                  "${lab.device.stepFinal?.trackId}, tap "
                  "${lab.device.userAction?.trackId}, lease "
                  "${lab.device.hasLease})",
            if (lab.device.recordingDays.isNotEmpty)
              'the days of the support report',
            for (final suffix in const <String>['', '-wal', '.damaged'])
              if (File('${lab.databasePath}$suffix') case final file
                  when file.existsSync() &&
                      latin1
                          .decode(file.readAsBytesSync())
                          .contains(PhoneLab.firstOwner.userId))
                'the file$suffix',
            if (lab.device.journal.isNotEmpty) 'the journal',
          ];

      TrackErasureReport? report;
      final killed = lab.killed;
      await Future.any<void>(<Future<void>>[
        lab.tracking.storage
            .eraseEverything(confirmed: true)
            .then<void>((value) => report = value, onError: (Object _) {}),
        killed,
      ]);
      await lab.settle();
      if (reached == null) return;
      if (report?.status == 'completed' && (await traces()).isNotEmpty) {
        return problem('it said "completed" but left ${await traces()}');
      }

      // The app opens, and the person tries again.
      if (step.isEven) lab.device.restartService();
      await lab.open();
      await lab.settle();
      final again = await lab.tracking.storage.eraseEverything(confirmed: true);
      if (again.status != 'completed') problem('again: ${again.status}');
      final left = await traces();
      if (left.isNotEmpty) problem('still in $left');
      if (lab.device.isTracking) problem('the phone still records');
      await lab.open(owner: PhoneLab.secondOwner);
      final others = await lab.query(
        'SELECT track.user_id, (SELECT COUNT(*) FROM track_points AS point '
        'WHERE point.track_id = track.id) AS fixes FROM tracks AS track',
      );
      if (others.length != 1 || others.single['fixes'] != 3) {
        problem('others have $others');
      }
      await _record(lab, PhoneLab.secondOwner, 2);
      await lab.tracking.completeCurrentTrack();
    });
    return reached != null;
  }

  for (final (name, native, database)
      in <(String, NativeFault?, DatabaseFault?)>[
    ('a call is refused', NativeFault.refused, null),
    ('a call is not answered', NativeFault.unanswered, null),
    ('killed after a call', NativeFault.killedAfterwards, null),
    ('a write is refused', null, DatabaseFault.refused),
    ('killed before a write', null, DatabaseFault.killedBefore),
    ('killed after a write', null, DatabaseFault.killedAfterwards),
  ]) {
    test(name, () async {
      final problems = <String>[];
      var step = 0;
      while (await tryStep(
        step,
        native: native,
        database: database,
        problems: problems,
      )) {
        step += 1;
      }
      expect(step, greaterThan(3));
      expect(problems, isEmpty, reason: '\n${problems.join('\n')}');
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
