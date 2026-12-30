import 'dart:async';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';
import 'phone_lab.dart';

/// A route with two fixes; the second is still on its way.
Future<void> _record(PhoneLab lab) async {
  await lab.tracking.startNewTrack(
    const TrackStartRequest(owner: PhoneLab.firstOwner, routeId: 'one'),
  );
  lab.recordFix();
  await lab.settle();
  lab.recordFix();
}

/// Yesterday's route, which the server has, and one that records today.
Future<void> _yesterdayAndToday(PhoneLab lab) async {
  final server = lab.uploader = LabUploader();
  await lab.open();
  final old = await lab.tracking.startNewTrack(
    const TrackStartRequest(owner: PhoneLab.firstOwner, routeId: 'old'),
  );
  lab.recordFix();
  lab.recordFix();
  await lab.tracking.completeCurrentTrack();
  await lab.until(() => server.completed.contains(old.track.id));
  await lab.settle();
  lab.deletable.add(old.track.id);
  await lab.sleep(const Duration(days: 1));
  await _record(lab);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  runFaultMatrix(
    FaultScenario(
      'Delete old routes while recording',
      before: _yesterdayAndToday,
      reaches: const <String>{'clear'},
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.storage.deleteRoutesBefore(
          lab.now.subtract(const Duration(hours: 12)),
          confirmed: true,
        );
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'A damaged database is found while a route records',
      before: (lab) async {
        lab.packageKeepsDatabase = true;
        await lab.open();
        await _record(lab);
        await lab.settle();
        lab.kill();
        lab.device.restartService();
        lab.recordFix();
      },
      reaches: const <String>{'checkRouteDatabase', 'setAsideRouteDatabase'},
      // The phone checks a large database after the app opened, moves it
      // away and the app reads it into a new one. A fix arrives meanwhile.
      // Opening itself has its own scenarios.
      command: (lab, arm) async {
        final checked = Completer<void>();
        await lab.open(
          prepare: (app) => app.tracker
            ..routeDatabaseDamaged = true
            ..routeDatabaseCheck = checked.future,
        );
        await lab.settle();
        arm(lab.app);
        checked.complete();
        lab.recordFix();
        await lab.settle();
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Android deletes the database while a route records',
      before: (lab) async {
        lab.packageKeepsDatabase = true;
        await lab.open();
        await _record(lab);
        await lab.settle();
      },
      reaches: const <String>{'setAsideRouteDatabase', 'prepareRouteDatabase'},
      // Between two checks Android deletes the database at a damaged page.
      // The phone had it open, writes it out and tells the app, which goes
      // on in a new database and reads the routes back. A fix arrives
      // meanwhile.
      command: (lab, arm) async {
        arm(lab.app);
        await lab.app.tracker.androidDeletesRouteDatabase();
        lab.recordFix();
        await lab.settle();
      },
    ),
  );
}
