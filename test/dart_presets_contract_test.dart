import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

// IOS-3: Kotlin and Swift parse every accuracy preset exactly as Dart sends
// it. Regenerate the three copies after a preset change with
//   UPDATE_DART_PRESETS=1 flutter test test/dart_presets_contract_test.dart

const _copies = <String>[
  'test/fixtures/cross_language/dart_presets_v1.json',
  'android/src/test/resources/dart_presets_v1.json',
  'example/ios/RunnerTests/dart_presets_v1.json',
];

/// The presets sampling policy 2 changes.
const _unfiltered = <TrackingAccuracy>{
  TrackingAccuracy.high,
  TrackingAccuracy.precised,
};

String _fixture() {
  final presets = <Map<String, Object?>>[
    for (final accuracy in TrackingAccuracy.values)
      <String, Object?>{
        'accuracy': accuracy.name,
        'configuration': TrackingConfig(accuracy: accuracy).toMap(),
        'expected': <String, Object?>{
          'unfilteredMovingStream': _unfiltered.contains(accuracy),
          'movingIntervalMs':
              TrackingConfig(accuracy: accuracy).movingInterval.inMilliseconds,
          'movingDistanceFilterMeters':
              TrackingConfig(accuracy: accuracy).movingDistanceFilterMeters,
        },
      },
  ];
  return '${const JsonEncoder.withIndent('  ').convert(<String, Object?>{
        'version': 1,
        'presets': presets,
      })}\n';
}

void main() {
  test('the shared fixture is what Dart sends for every preset', () {
    final fixture = _fixture();
    if (Platform.environment['UPDATE_DART_PRESETS'] == '1') {
      for (final path in _copies) {
        File(path).writeAsStringSync(fixture);
      }
    }
    for (final path in _copies) {
      expect(File(path).readAsStringSync(), fixture, reason: path);
    }
  });
}
