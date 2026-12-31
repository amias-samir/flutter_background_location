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

Future<void> _changeSettings(PhoneLab lab, void Function(LabApp app) arm) {
  arm(lab.app);
  return (lab.tracking as TrackingConfigurationController).updateTrackingConfig(
    const TrackingConfig(accuracy: TrackingAccuracy.medium),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  runFaultMatrix(
    const FaultScenario(
      'New settings while recording',
      reaches: <String>{'updateConfig'},
      before: _record,
      command: _changeSettings,
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'New settings while waiting',
      reaches: const <String>{'updateConfig'},
      before: (lab) async {
        await _record(lab);
        lab.device.setBlocker(
          CaptureBlocker.locationServicesDisabled,
          since: lab.now,
        );
        await lab.settle();
      },
      command: _changeSettings,
    ),
  );
}
