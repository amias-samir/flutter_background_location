import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';
import 'phone_lab.dart';

const _request = TrackStartRequest(owner: PhoneLab.firstOwner, routeId: 'one');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  runFaultMatrix(
    FaultScenario(
      'Start',
      reaches: const <String>{'start'},
      before: (lab) => lab.open(),
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.startNewTrack(_request);
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Resume after Pause',
      reaches: const <String>{'start'},
      before: (lab) async {
        await lab.open();
        await lab.tracking.startNewTrack(_request);
        lab.recordFix();
        await lab.tracking.pauseCurrentTrack();
      },
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.resumeCurrentTrack();
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Resume after an interruption',
      reaches: const <String>{'start'},
      before: (lab) async {
        await lab.open();
        await lab.tracking.startNewTrack(_request);
        lab.recordFix();
        lab.device.interrupt();
        await lab.settle();
      },
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.resumeCurrentTrack();
      },
    ),
  );
}
