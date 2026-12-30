import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';
import 'phone_lab.dart';

/// The first day of a Trip with two fixes; the second is still on its way.
Future<String> _record(PhoneLab lab) async {
  await lab.open(uploader: LabUploader());
  final started = await lab.tracking.startTrip(
    const TripStartRequest(routeId: 'trip'),
  );
  lab.recordFix();
  await lab.settle();
  lab.recordFix();
  return started.trip.id;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String tripId;

  runFaultMatrix(
    FaultScenario(
      'End day',
      reaches: const <String>{'stop'},
      before: _record,
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.endCurrentDay();
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Complete a Trip',
      reaches: const <String>{'stop'},
      before: (lab) async => tripId = await _record(lab),
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.completeTrip(tripId);
      },
    ),
  );

  runFaultMatrix(
    FaultScenario(
      'Complete a Trip between two days',
      reaches: const <String>{'isRunning', 'runtimeState'},
      before: (lab) async {
        tripId = await _record(lab);
        await lab.tracking.endCurrentDay();
      },
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.completeTrip(tripId);
      },
    ),
  );
}
