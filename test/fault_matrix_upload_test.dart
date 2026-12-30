import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_background_location_tracker/src/application/upload_cadence.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';
import 'phone_lab.dart';

/// A route whose next fix starts an upload: the app sends 25 at a time.
Future<void> _recordWith(PhoneLab lab, LabUploader server) async {
  lab.uploader = server;
  await lab.open();
  await lab.tracking.startNewTrack(
    const TrackStartRequest(owner: PhoneLab.firstOwner, routeId: 'one'),
  );
  for (var fix = 0; fix < UploadCadence.defaultPointCount - 2; fix += 1) {
    lab.recordFix();
  }
  await lab.settle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // The phone is kept awake for an upload and let go afterwards.
  runFaultMatrix(
    FaultScenario(
      'An upload while recording',
      before: (lab) => _recordWith(lab, LabUploader()),
      reaches: const <String>{'holdProcessor', 'releaseProcessor'},
      command: (lab, arm) async {
        arm(lab.app);
        lab.recordFix();
        lab.recordFix();
        await lab.settle();
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      "Complete while the host's upload throws",
      before: (lab) => _recordWith(lab, LabUploader()..fails = true),
      reaches: const <String>{'holdProcessor', 'stop'},
      command: (lab, arm) {
        arm(lab.app);
        lab.recordFix();
        lab.recordFix();
        return lab.tracking.completeCurrentTrack();
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Complete while the server never answers',
      before: (lab) => _recordWith(lab, LabUploader()..hangs = true),
      reaches: const <String>{'holdProcessor', 'stop'},
      command: (lab, arm) {
        arm(lab.app);
        lab.recordFix();
        lab.recordFix();
        return lab.tracking.completeCurrentTrack();
      },
    ),
  );
}
