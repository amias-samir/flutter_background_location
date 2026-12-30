import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';

const _request = TripStartRequest(routeId: 'trip', dayLabel: 'Day 1');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  runFaultMatrix(
    FaultScenario(
      'Start a Trip',
      reaches: const <String>{'start'},
      before: (lab) => lab.open(),
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.startTrip(_request);
      },
    ),
  );

  late String tripId;
  runFaultMatrix(
    FaultScenario(
      'Continue a Trip',
      reaches: const <String>{'start'},
      before: (lab) async {
        await lab.open();
        tripId = (await lab.tracking.startTrip(_request)).trip.id;
        lab.recordFix();
        await lab.tracking.endCurrentDay();
      },
      command: (lab, arm) {
        arm(lab.app);
        return lab.tracking.continueTrip(tripId);
      },
    ),
  );
}
