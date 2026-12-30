import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';
import 'phone_lab.dart';

Future<void> _record(PhoneLab lab) async {
  lab.packageKeepsDatabase = true;
  await lab.open();
  await lab.tracking.startNewTrack(
    const TrackStartRequest(owner: PhoneLab.firstOwner, routeId: 'one'),
  );
  lab.recordFix();
  await lab.settle();
}

Future<void> _open(PhoneLab lab, void Function(LabApp app) arm) =>
    lab.open(prepare: arm);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  runFaultMatrix(
    FaultScenario(
      'First opening',
      newInstall: true,
      // The package keeps the database, as for nearly every host: the phone
      // says where it lies and checks it.
      before: (lab) async => lab.packageKeepsDatabase = true,
      reaches: const <String>{'prepareRouteDatabase', 'checkRouteDatabase'},
      command: _open,
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Opening after a crash',
      reaches: const <String>{
        'initialize',
        'pendingLocationPage',
        'acknowledgeLocations'
      },
      before: (lab) async {
        await _record(lab);
        lab.recordFix();
        lab.kill();
      },
      command: _open,
    ),
  );
}
