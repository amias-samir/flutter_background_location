import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';

/// Switches for field tests of the package, off in every normal build. An app
/// of your own does not need this file.
///
/// ```shell
/// flutter run --profile --dart-define=fullRoutes=true --dart-define=stillAccuracy=low
/// ```
abstract final class FieldTest {
  static const _fullRoutes = bool.fromEnvironment('fullRoutes');
  static const _stillAccuracy = String.fromEnvironment('stillAccuracy');

  /// Whether this is a test build. Its routes never take over the settings of
  /// an earlier one, so they are recorded as the title says.
  static const isOn = _fullRoutes || _stillAccuracy != '';

  /// Keeps every detail of a route, which only debug builds do otherwise.
  static const recordingDetail = _fullRoutes
      ? RouteRecordingDetail.full
      : RouteRecordingDetail.automatic;

  /// The accuracy an iPhone asks for at stops: `medium` is 10 m, `low` 100 m.
  /// Null leaves it to the accuracy the user chose.
  static final TrackingAccuracy? stillAccuracy = TrackingAccuracy.values
      .asNameMap()[_stillAccuracy];

  /// The title of the main page. It names a test build, so nobody records a
  /// test with the wrong one.
  static final String title = <String>[
    isOn ? 'Field test' : 'Location tracker',
    if (stillAccuracy case final accuracy?) '${accuracy.name} at stops',
  ].join(', ');
}
