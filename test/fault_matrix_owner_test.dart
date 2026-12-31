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
  lab.recordFix();
}

Future<void> _switchOwner(PhoneLab lab) => lab.tracking.switchOwner(
      PhoneLab.secondOwner,
      policy: OwnerSwitchPolicy.pauseAndPreserveCurrent,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  runFaultMatrix(
    FaultScenario(
      'Switch accounts while recording',
      reaches: const <String>{'pause'},
      before: _record,
      command: (lab, arm) {
        arm(lab.app);
        return _switchOwner(lab);
      },
      userAfterwards: PhoneLab.secondOwner,
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Start while another account has a paused route',
      reaches: const <String>{'stop', 'start'},
      before: (lab) async {
        await _record(lab);
        await _switchOwner(lab);
      },
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.startNewTrack(
          const TrackStartRequest(owner: PhoneLab.secondOwner, routeId: 'two'),
        );
      },
      user: PhoneLab.secondOwner,
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Abort',
      reaches: const <String>{'stop', 'clear'},
      before: _record,
      command: (lab, arm) {
        arm(lab.app);
        return (lab.tracking as TrackingPrivacyController).abortCurrentTrack(
          const AbortTrackRequest(reason: 'test'),
        );
      },
    ),
  );
}
