import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';
import 'phone_lab.dart';

/// A route with two fixes; the second is still on its way.
Future<void> _record(PhoneLab lab) async {
  await lab.open(uploader: LabUploader());
  await lab.tracking.startNewTrack(
    const TrackStartRequest(owner: PhoneLab.firstOwner, routeId: 'one'),
  );
  lab.recordFix();
  await lab.settle();
  lab.recordFix();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  runFaultMatrix(
    FaultScenario(
      'Pause',
      reaches: const <String>{'pause'},
      before: _record,
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.pauseCurrentTrack();
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Complete',
      reaches: const <String>{'stop'},
      before: _record,
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.completeCurrentTrack();
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Complete after Pause',
      reaches: const <String>{'stop'},
      before: (lab) async {
        await _record(lab);
        await lab.tracking.pauseCurrentTrack();
      },
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.completeCurrentTrack();
      },
    ),
  );
}
