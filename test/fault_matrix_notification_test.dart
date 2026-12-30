import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fault_matrix.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final action in NativeUserActionType.values) {
    runFaultMatrix(
      FaultScenario(
        'Opening after ${action.name} in the notification',
        reaches: const <String>{
          'pendingUserAction',
          'acknowledgePendingUserAction',
        },
        before: (lab) async {
          await lab.open();
          await lab.tracking.startTrip(const TripStartRequest(routeId: 'trip'));
          lab.recordFix();
          await lab.settle();
          lab.kill();
          lab.device.restartService();
          lab.recordFix();
          lab.device.tapNotification(action);
          lab.kill();
        },
        command: (lab, arm) => lab.open(prepare: arm),
      ),
    );
  }
}
