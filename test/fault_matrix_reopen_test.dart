import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';
import 'phone_lab.dart';

Future<void> _record(PhoneLab lab) async {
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
      'Opening while the phone records',
      reaches: const <String>{
        'initialize',
        'runtimeState',
        'pendingLocationPage'
      },
      before: (lab) async {
        await _record(lab);
        lab.kill();
        lab.device.restartService();
        lab
          ..recordFix()
          ..recordFix();
      },
      command: _open,
    ),
  );
}
