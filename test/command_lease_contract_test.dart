import 'dart:convert';
import 'dart:io';

import 'package:flutter_background_location_tracker/flutter_background_location_tracker.dart';
import 'package:flutter_test/flutter_test.dart';

import 'native_session_fake.dart';
import 'test_support.dart';

/// The Dart fake obeys the lease contract Kotlin and Swift replay, so client
/// tests built on it fail where a phone would refuse the command.
void main() {
  final contract = jsonDecode(
    readFixture('cross_language/command_lease_v1.json'),
  ) as Map<String, Object?>;

  for (final raw in contract['scenarios']! as List<Object?>) {
    final scenario = raw! as Map<String, Object?>;
    test('command lease: ${scenario['name']}', () {
      final session = scenario['session']! as Map<String, Object?>;
      final device = FakeNativeDevice()
        ..trackId = session['trackId'] as String?
        ..state = session['state']! as String
        ..sessionControlToken = session['token'] as String?
        ..capturing = session['live']! as bool;
      for (final rawStep in scenario['steps']! as List<Object?>) {
        final step = rawStep! as Map<String, Object?>;
        String outcome(String Function() action) {
          try {
            return action();
          } on TrackingNativeException catch (error) {
            return error.code;
          }
        }

        switch (step['op']) {
          case 'acquire':
            expect(
              outcome(() {
                device.acquire(
                  step['engine']! as String,
                  step['trackId']! as String,
                  step['token']! as String,
                );
                return 'ok';
              }),
              step['expect'],
              reason: '$step',
            );
          case 'begin':
            final engine = step['engine']! as String;
            expect(
              outcome(
                () => device.begin(
                  engine: engine,
                  leaseToken: device.leaseTokenOf(engine),
                  track: step['trackId']! as String,
                  token: step['token']! as String,
                  commandId: step['commandId']! as String,
                  expectedRevision: step['revision']! as int,
                )
                    ? 'replayed'
                    : 'ok',
              ),
              step['expect'],
              reason: '$step',
            );
          case 'complete':
            expect(device.complete(), step['expectRevision']);
          case 'fail':
            device.fail();
          case 'release':
            device.release(step['engine']! as String, null);
          case 'session':
            device
              ..trackId = step['trackId'] as String?
              ..state = step['state']! as String
              ..capturing = step['live']! as bool;
        }
      }
    });
  }

  test('the lease contract copies are byte-identical', () {
    final canonical = File(
      'test/fixtures/cross_language/command_lease_v1.json',
    ).readAsBytesSync();
    for (final copy in const <String>[
      'android/src/test/resources/command_lease_v1.json',
      'example/ios/RunnerTests/command_lease_v1.json',
    ]) {
      expect(File(copy).readAsBytesSync(), canonical, reason: copy);
    }
  });
}
